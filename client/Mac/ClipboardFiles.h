/* Передача файлов через общий буфер обмена RDP (FileGroupDescriptorW / FileContents). */
#import <Foundation/Foundation.h>
#import "mfreerdp.h"
#import "freerdp/client/cliprdr.h"

/* Имена форматов Windows для списка файлов и их содержимого. */
#define MAC_CLIP_FORMAT_FILE_GROUP "FileGroupDescriptorW"
#define MAC_CLIP_FORMAT_FILE_CONTENTS "FileContents"

/* Mac → Windows: запомнить скопированные в Finder файлы (YES, если есть что передавать). */
BOOL mac_cliprdr_files_set_local(mfContext* mfc, NSArray<NSURL*>* urls);
void mac_cliprdr_files_clear_local(mfContext* mfc);
BOOL mac_cliprdr_files_local_active(mfContext* mfc);

/* Поток форматов: два формата (список и содержимое) для объявления серверу. */
UINT32 mac_cliprdr_files_format_ids(mfContext* mfc, UINT32* groupId, UINT32* contentsId);

/* Ответ на запрос данных FileGroupDescriptorW от сервера. Возвращает YES, если формат обработан. */
BOOL mac_cliprdr_files_answer_format_request(CliprdrClientContext* cliprdr, UINT32 requestedFormatId);

UINT mac_cliprdr_files_server_contents_request(CliprdrClientContext* cliprdr,
                                               const CLIPRDR_FILE_CONTENTS_REQUEST* request);
UINT mac_cliprdr_files_server_contents_response(CliprdrClientContext* cliprdr,
                                                const CLIPRDR_FILE_CONTENTS_RESPONSE* response);

/* Windows → Mac: формат сервера — список файлов? */
BOOL mac_cliprdr_files_is_group_format(const CLIPRDR_FORMAT* format);
/* Данные FileGroupDescriptorW получены: начать загрузку файлов во временную папку. */
UINT mac_cliprdr_files_begin_download(CliprdrClientContext* cliprdr, const BYTE* data, UINT32 size);

/* Освободить состояние (отключение, новая загрузка). */
void mac_cliprdr_files_shutdown(mfContext* mfc);
