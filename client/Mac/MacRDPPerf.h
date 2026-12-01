/**
 * MacRDP: замеры отзывчивости (кодек, декодирование, рендер, ввод->кадр, FPS, CPU).
 *
 * Включение: переменная окружения MACRDP_PERF=1 или
 *   defaults write <bundle-id> MacRDPPerf -bool YES
 * Раз в секунду строка пишется в лог (тег com.freerdp.client.mac.perf)
 * и в подзаголовок окна.
 */

#ifndef FREERDP_CLIENT_MAC_PERF_H
#define FREERDP_CLIENT_MAC_PERF_H

#import <Cocoa/Cocoa.h>
#include <freerdp/client/rdpgfx.h>

BOOL mac_perf_enabled(void);
UINT64 mac_perf_now_ns(void);

/* Поток декодера. */
void mac_perf_note_surface_command(UINT32 codecId, UINT64 elapsedNs);
void mac_perf_note_server_frame(void);
void mac_perf_add_writer_wait(UINT64 elapsedNs);

/* Главный поток. */
void mac_perf_note_input(void);
void mac_perf_add_render_wait(UINT64 elapsedNs);
void mac_perf_add_drawable_wait(UINT64 elapsedNs);
void mac_perf_note_present(NSWindow *window);

/* Запоминает TCP-сокет соединения для замера RTT и трафика. */
void mac_perf_hook_transport(rdpContext *context);

/* Оборачивает RdpgfxClientContext::SurfaceCommand для учёта кодека и времени. */
void mac_perf_hook_gfx(RdpgfxClientContext *gfx);

#endif /* FREERDP_CLIENT_MAC_PERF_H */
