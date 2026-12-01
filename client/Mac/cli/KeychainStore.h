#ifndef MACRDP_KEYCHAIN_STORE_H
#define MACRDP_KEYCHAIN_STORE_H

#import <Foundation/Foundation.h>

BOOL MacRDPKeychainStorePassword(NSString *profileIdentifier, NSString *password);
NSString *MacRDPKeychainCopyPassword(NSString *profileIdentifier);
void MacRDPKeychainDeletePassword(NSString *profileIdentifier);

/* The *AllowingUI variants may show the macOS keychain approval dialog (an
 * ad-hoc signed build gets a new code identity after every rebuild). They
 * block until the user answers, so never call them on the main thread. */
BOOL MacRDPKeychainStorePasswordAllowingUI(NSString *profileIdentifier, NSString *password);
NSString *MacRDPKeychainCopyPasswordAllowingUI(NSString *profileIdentifier);

/* Reports whether a password item exists without reading the secret, so it
 * never prompts and is cheap enough for the main thread. */
BOOL MacRDPKeychainHasPassword(NSString *profileIdentifier);

#endif
