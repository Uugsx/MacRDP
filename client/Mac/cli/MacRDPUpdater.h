/* Проверка обновлений MacRDP через GitHub Releases (скачивание, проверка SHA-256, подмена приложения и перезапуск). */
#import <Cocoa/Cocoa.h>

@interface MacRDPUpdater : NSObject

/* Пункт меню «Проверить обновления…»: всегда сообщает результат. */
+ (void)checkInteractively;

/* Тихая проверка при запуске: не чаще раза в сутки, сообщает только о новой версии.
 * Отключается: defaults write FreeRDP.Mac MacRDPAutoUpdateCheck -bool NO */
+ (void)checkAutomatically;

/* Сравнение версий вида "1.0.1" / "v1.2": YES, если latest новее current. Для тестов. */
+ (BOOL)isVersion:(NSString *)latest newerThan:(NSString *)current;

@end
