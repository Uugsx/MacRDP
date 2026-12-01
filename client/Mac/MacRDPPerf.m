/**
 * MacRDP: замеры отзывчивости. См. MacRDPPerf.h.
 */

#import "MacRDPPerf.h"

#include <stdatomic.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

#include <winpr/sysinfo.h>
#include <freerdp/log.h>
#include <freerdp/codec/h264.h>
#include <freerdp/channels/rdpgfx.h>
#include <freerdp/transport_io.h>

#define TAG CLIENT_TAG("mac.perf")

static const UINT64 kNsPerMs = 1000000ULL;
static const UINT64 kNsPerSec = 1000000000ULL;
/* Ответ позже этого порога не связываем с вводом (сервер мог перерисоваться сам). */
static const UINT64 kInputLatencyLimitNs = 2ULL * 1000000000ULL;

enum
{
	PERF_CODEC_SLOTS = 8
};

typedef struct
{
	atomic_uint_fast64_t count;
	atomic_uint_fast64_t totalNs;
	atomic_uint_fast64_t maxNs;
} PerfCounter;

static PerfCounter perfSurface[PERF_CODEC_SLOTS];
static PerfCounter perfWriterWait;
static PerfCounter perfRenderWait;
static PerfCounter perfDrawableWait;
static PerfCounter perfInputLatency;
static atomic_uint_fast64_t perfServerFrames;
static atomic_uint_fast64_t perfPresented;
static atomic_uint_fast64_t perfPendingInputNs;
static atomic_uint_fast64_t perfLastContentNs;

static pcRdpgfxSurfaceCommand perfOriginalSurfaceCommand = nullptr;
static pTCPConnect perfOriginalTCPConnect = nullptr;
static atomic_int perfSocket = -1;
static NSWindow *perfWindow = nil; /* только главный поток, без retain */
static dispatch_source_t perfTimer = nullptr;

static const char *perf_codec_names[PERF_CODEC_SLOTS] = {
	"Uncompressed", "RemoteFX", "ClearCodec", "Planar", "AVC420", "AVC444", "Progressive", "Other"
};

static size_t perf_codec_slot(UINT32 codecId)
{
	switch (codecId)
	{
		case RDPGFX_CODECID_UNCOMPRESSED:
			return 0;
		case RDPGFX_CODECID_CAVIDEO:
			return 1;
		case RDPGFX_CODECID_CLEARCODEC:
			return 2;
		case RDPGFX_CODECID_PLANAR:
			return 3;
		case RDPGFX_CODECID_AVC420:
			return 4;
		case RDPGFX_CODECID_AVC444:
		case RDPGFX_CODECID_AVC444v2:
			return 5;
		case RDPGFX_CODECID_CAPROGRESSIVE:
		case RDPGFX_CODECID_CAPROGRESSIVE_V2:
			return 6;
		default:
			return 7;
	}
}

static void perf_counter_add(PerfCounter *counter, UINT64 valueNs)
{
	atomic_fetch_add_explicit(&counter->count, 1, memory_order_relaxed);
	atomic_fetch_add_explicit(&counter->totalNs, valueNs, memory_order_relaxed);
	uint_fast64_t current = atomic_load_explicit(&counter->maxNs, memory_order_relaxed);
	while (valueNs > current &&
	       !atomic_compare_exchange_weak_explicit(&counter->maxNs, &current, valueNs,
	                                              memory_order_relaxed, memory_order_relaxed))
	{
	}
}

typedef struct
{
	UINT64 count;
	UINT64 totalNs;
	UINT64 maxNs;
} PerfSnapshot;

static PerfSnapshot perf_counter_take(PerfCounter *counter)
{
	PerfSnapshot snapshot;
	snapshot.count = atomic_exchange_explicit(&counter->count, 0, memory_order_relaxed);
	snapshot.totalNs = atomic_exchange_explicit(&counter->totalNs, 0, memory_order_relaxed);
	snapshot.maxNs = atomic_exchange_explicit(&counter->maxNs, 0, memory_order_relaxed);
	return snapshot;
}

static double perf_avg_ms(UINT64 totalNs, UINT64 count)
{
	return (count > 0) ? ((double)totalNs / (double)count) / (double)kNsPerMs : 0.0;
}

static double perf_ms(UINT64 ns)
{
	return (double)ns / (double)kNsPerMs;
}

BOOL mac_perf_enabled(void)
{
	static BOOL enabled = NO;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		const char *env = getenv("MACRDP_PERF");
		enabled = (env && env[0] != '\0' && env[0] != '0') ||
		          [[NSUserDefaults standardUserDefaults] boolForKey:@"MacRDPPerf"];
		if (enabled)
			WLog_INFO(TAG, "MacRDP perf metrics enabled");
	});
	return enabled;
}

UINT64 mac_perf_now_ns(void)
{
	return winpr_GetTickCount64NS();
}

void mac_perf_note_surface_command(UINT32 codecId, UINT64 elapsedNs)
{
	perf_counter_add(&perfSurface[perf_codec_slot(codecId)], elapsedNs);
}

void mac_perf_note_server_frame(void)
{
	atomic_fetch_add_explicit(&perfServerFrames, 1, memory_order_relaxed);
	atomic_store_explicit(&perfLastContentNs, mac_perf_now_ns(), memory_order_relaxed);
}

void mac_perf_add_writer_wait(UINT64 elapsedNs)
{
	perf_counter_add(&perfWriterWait, elapsedNs);
}

void mac_perf_note_input(void)
{
	uint_fast64_t expected = 0;
	/* Засекаем первое событие; последующие до ответа сервера не сдвигают метку. */
	(void)atomic_compare_exchange_strong(&perfPendingInputNs, &expected, mac_perf_now_ns());
}

void mac_perf_add_render_wait(UINT64 elapsedNs)
{
	perf_counter_add(&perfRenderWait, elapsedNs);
}

void mac_perf_add_drawable_wait(UINT64 elapsedNs)
{
	perf_counter_add(&perfDrawableWait, elapsedNs);
}

static UINT64 perf_cpu_time_ns(void)
{
	struct rusage usage = { 0 };
	if (getrusage(RUSAGE_SELF, &usage) != 0)
		return 0;
	const UINT64 user = (UINT64)usage.ru_utime.tv_sec * kNsPerSec + (UINT64)usage.ru_utime.tv_usec * 1000ULL;
	const UINT64 sys = (UINT64)usage.ru_stime.tv_sec * kNsPerSec + (UINT64)usage.ru_stime.tv_usec * 1000ULL;
	return user + sys;
}

static void perf_report(void)
{
	static UINT64 lastWallNs = 0;
	static UINT64 lastCpuNs = 0;

	const UINT64 wallNs = mac_perf_now_ns();
	const UINT64 cpuNs = perf_cpu_time_ns();
	const double seconds = (lastWallNs > 0 && wallNs > lastWallNs)
	                           ? (double)(wallNs - lastWallNs) / (double)kNsPerSec
	                           : 1.0;
	const double cpuPercent = (lastWallNs > 0 && wallNs > lastWallNs && cpuNs >= lastCpuNs)
	                              ? 100.0 * (double)(cpuNs - lastCpuNs) / (double)(wallNs - lastWallNs)
	                              : 0.0;
	lastWallNs = wallNs;
	lastCpuNs = cpuNs;

	NSMutableString *codecs = [NSMutableString string];
	UINT64 surfaceCount = 0;
	UINT64 surfaceTotalNs = 0;
	for (size_t index = 0; index < PERF_CODEC_SLOTS; index++)
	{
		const PerfSnapshot snapshot = perf_counter_take(&perfSurface[index]);
		if (snapshot.count == 0)
			continue;
		[codecs appendFormat:@"%s%s×%llu", (codecs.length > 0) ? " " : "",
		                     perf_codec_names[index], (unsigned long long)snapshot.count];
		surfaceCount += snapshot.count;
		surfaceTotalNs += snapshot.totalNs;
	}
	if (codecs.length == 0)
		[codecs appendString:@"—"];

	H264_PERF_STATS h264 = { 0 };
	h264_perf_stats_take(&h264);

	const PerfSnapshot writer = perf_counter_take(&perfWriterWait);
	const PerfSnapshot render = perf_counter_take(&perfRenderWait);
	const PerfSnapshot drawable = perf_counter_take(&perfDrawableWait);
	const PerfSnapshot input = perf_counter_take(&perfInputLatency);
	const UINT64 serverFrames = atomic_exchange_explicit(&perfServerFrames, 0, memory_order_relaxed);
	const UINT64 presented = atomic_exchange_explicit(&perfPresented, 0, memory_order_relaxed);

	NSString *h264Text =
	    (h264.frames > 0)
	        ? [NSString stringWithFormat:@" | H264 декод %.2f мс, цвет %.2f мс, VT-напрямую %llu%%",
	                                     perf_avg_ms(h264.decodeNs, h264.frames),
	                                     perf_avg_ms(h264.convertNs, h264.frames),
	                                     (unsigned long long)(h264.directFrames * 100 / h264.frames)]
	        : @"";
	NSString *inputText =
	    (input.count > 0)
	        ? [NSString stringWithFormat:@" | ввод→кадр %.0f мс (макс %.0f)",
	                                     perf_avg_ms(input.totalNs, input.count), perf_ms(input.maxNs)]
	        : @"";

	static UINT64 lastRxBytes = 0;
	static UINT64 lastRetransmitBytes = 0;
	NSString *netText = @"";
	const int sock = atomic_load_explicit(&perfSocket, memory_order_relaxed);
	struct tcp_connection_info tcpInfo = { 0 };
	socklen_t tcpInfoLen = sizeof(tcpInfo);
	if ((sock >= 0) &&
	    (getsockopt(sock, IPPROTO_TCP, TCP_CONNECTION_INFO, &tcpInfo, &tcpInfoLen) == 0))
	{
		const UINT64 rx = tcpInfo.tcpi_rxbytes;
		const UINT64 retransmit = tcpInfo.tcpi_txretransmitbytes;
		const UINT64 rxDelta = (rx >= lastRxBytes) ? rx - lastRxBytes : 0;
		const UINT64 retransmitDelta =
		    (retransmit >= lastRetransmitBytes) ? retransmit - lastRetransmitBytes : 0;
		lastRxBytes = rx;
		lastRetransmitBytes = retransmit;
		netText = [NSString
		    stringWithFormat:@" | сеть: RTT %u мс (сейчас %u), ↓ %.0f КБ/с, повторы ↑ %llu Б",
		                     tcpInfo.tcpi_srtt, tcpInfo.tcpi_rttcur,
		                     (double)rxDelta / 1024.0 / seconds,
		                     (unsigned long long)retransmitDelta];
	}

	NSString *line = [NSString
	    stringWithFormat:
	        @"%@ | %.0f к/с (сервер %.0f) | кадр %.2f мс%@ | ждёт буфер: декодер %.2f/%.1f, рендер "
	        @"%.2f/%.1f мс | drawable %.2f/%.1f мс%@%@ | CPU %.0f%%",
	        codecs, (double)presented / seconds, (double)serverFrames / seconds,
	        perf_avg_ms(surfaceTotalNs, surfaceCount), h264Text,
	        perf_avg_ms(writer.totalNs, writer.count), perf_ms(writer.maxNs),
	        perf_avg_ms(render.totalNs, render.count), perf_ms(render.maxNs),
	        perf_avg_ms(drawable.totalNs, drawable.count), perf_ms(drawable.maxNs), inputText, netText,
	        cpuPercent];

	WLog_INFO(TAG, "%s", [line UTF8String]);

	/* perfWindow не удерживается и может быть уже освобождён: сравниваем только
	 * адреса, не посылая ему сообщений, и работаем с живым окном из списка. */
	NSWindow *target = nil;
	for (NSWindow *window in [NSApp windows])
	{
		if (window == perfWindow)
		{
			target = window;
			break;
		}
	}
	if (!target)
		perfWindow = nil;
	else if ([target respondsToSelector:@selector(setSubtitle:)])
		target.subtitle = line;
}

static void perf_start_timer(void)
{
	if (perfTimer)
		return;
	perfTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	if (!perfTimer)
		return;
	dispatch_source_set_timer(perfTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)kNsPerSec),
	                          kNsPerSec, kNsPerSec / 10);
	dispatch_source_set_event_handler(perfTimer, ^{
		perf_report();
	});
	dispatch_resume(perfTimer);
}

void mac_perf_note_present(NSWindow *window)
{
	if (!mac_perf_enabled())
		return;

	perfWindow = window;
	perf_start_timer();
	atomic_fetch_add_explicit(&perfPresented, 1, memory_order_relaxed);

	const UINT64 inputNs = atomic_load_explicit(&perfPendingInputNs, memory_order_relaxed);
	if (inputNs == 0)
		return;
	const UINT64 contentNs = atomic_load_explicit(&perfLastContentNs, memory_order_relaxed);
	const UINT64 nowNs = mac_perf_now_ns();
	if (nowNs - inputNs > kInputLatencyLimitNs)
	{
		atomic_store_explicit(&perfPendingInputNs, 0, memory_order_relaxed);
		return;
	}
	if (contentNs > inputNs)
	{
		perf_counter_add(&perfInputLatency, nowNs - inputNs);
		atomic_store_explicit(&perfPendingInputNs, 0, memory_order_relaxed);
	}
}

static UINT perf_surface_command(RdpgfxClientContext *context, const RDPGFX_SURFACE_COMMAND *cmd)
{
	const UINT64 startNs = mac_perf_now_ns();
	const UINT rc = perfOriginalSurfaceCommand(context, cmd);
	if (cmd)
		mac_perf_note_surface_command(cmd->codecId, mac_perf_now_ns() - startNs);
	return rc;
}

void mac_perf_hook_gfx(RdpgfxClientContext *gfx)
{
	if (!mac_perf_enabled() || !gfx || !gfx->SurfaceCommand ||
	    gfx->SurfaceCommand == perf_surface_command)
		return;
	/* gdi ставит один и тот же обработчик всем сессиям, поэтому одной копии достаточно. */
	perfOriginalSurfaceCommand = gfx->SurfaceCommand;
	gfx->SurfaceCommand = perf_surface_command;
}

static int perf_tcp_connect(rdpContext *context, rdpSettings *settings, const char *hostname,
                            int port, DWORD timeout)
{
	const int sock = perfOriginalTCPConnect(context, settings, hostname, port, timeout);
	atomic_store_explicit(&perfSocket, sock, memory_order_relaxed);
	return sock;
}

void mac_perf_hook_transport(rdpContext *context)
{
	if (!mac_perf_enabled() || !context)
		return;
	const rdpTransportIo *current = freerdp_get_io_callbacks(context);
	if (!current || !current->TCPConnect || current->TCPConnect == perf_tcp_connect)
		return;
	rdpTransportIo io = *current;
	perfOriginalTCPConnect = io.TCPConnect;
	io.TCPConnect = perf_tcp_connect;
	if (!freerdp_set_io_callbacks(context, &io))
		WLog_WARN(TAG, "TCP metrics unavailable: io callbacks not replaced");
}
