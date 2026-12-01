#import "KeychainStore.h"

#import <Security/Security.h>
#import <LocalAuthentication/LocalAuthentication.h>

static NSString *const MacRDPKeychainService = @"com.freerdp.MacRDP.v2";

static NSDictionary *MacRDPKeychainQuery(NSString *profileIdentifier, BOOL useDataProtectionKeychain,
                                         BOOL allowInteraction)
{
	NSMutableDictionary *query = [@{
		(__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
		(__bridge id)kSecAttrService : MacRDPKeychainService,
		(__bridge id)kSecAttrAccount : profileIdentifier
	} mutableCopy];

	if (useDataProtectionKeychain)
	{
		if (@available(macOS 10.15, *))
			[query setObject:@YES forKey:(__bridge id)kSecUseDataProtectionKeychain];
	}

	/* A protected item may require an interactive approval when it was created
	 * by another app build. Never block the UI or leave a worker stuck in
	 * securityd; the RDP authentication dialog remains an immediate fallback. */
	if (!allowInteraction)
	{
		LAContext *authenticationContext = [[[LAContext alloc] init] autorelease];
		authenticationContext.interactionNotAllowed = YES;
		[query setObject:authenticationContext forKey:(__bridge id)kSecUseAuthenticationContext];
	}

	return [query autorelease];
}

static OSStatus MacRDPKeychainStoreWithQuery(NSString *profileIdentifier, NSData *passwordData,
                                             BOOL useDataProtectionKeychain, BOOL allowInteraction)
{
	NSDictionary *query = MacRDPKeychainQuery(profileIdentifier, useDataProtectionKeychain, allowInteraction);
	NSDictionary *attributes = @{
		(__bridge id)kSecValueData : passwordData
	};

	OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query,
	                                (__bridge CFDictionaryRef)attributes);
	if (status == errSecItemNotFound)
	{
		NSMutableDictionary *item = [query mutableCopy];
		[item setObject:passwordData forKey:(__bridge id)kSecValueData];
		if (useDataProtectionKeychain)
			[item setObject:(__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly
		          forKey:(__bridge id)kSecAttrAccessible];
		status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
		[item release];
	}
	else if (status != errSecSuccess && allowInteraction && !useDataProtectionKeychain)
	{
		/* An item written by an earlier build may refuse the update after the
		 * user declined access to it. Replace it with an item owned by this build. */
		(void)SecItemDelete((__bridge CFDictionaryRef)query);
		NSMutableDictionary *item = [query mutableCopy];
		[item setObject:passwordData forKey:(__bridge id)kSecValueData];
		status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
		[item release];
	}

	return status;
}

static BOOL MacRDPKeychainStore(NSString *profileIdentifier, NSString *password, BOOL allowInteraction)
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return NO;

	if (![password isKindOfClass:[NSString class]] || [password length] == 0)
	{
		NSDictionary *protectedQuery = MacRDPKeychainQuery(profileIdentifier, YES, allowInteraction);
		NSDictionary *legacyQuery = MacRDPKeychainQuery(profileIdentifier, NO, allowInteraction);
		(void)SecItemDelete((__bridge CFDictionaryRef)protectedQuery);
		(void)SecItemDelete((__bridge CFDictionaryRef)legacyQuery);
		return YES;
	}

	NSData *passwordData = [password dataUsingEncoding:NSUTF8StringEncoding];
	if (!passwordData)
		return NO;

	OSStatus status = MacRDPKeychainStoreWithQuery(profileIdentifier, passwordData, YES, allowInteraction);
	if (status != errSecSuccess)
		status = MacRDPKeychainStoreWithQuery(profileIdentifier, passwordData, NO, allowInteraction);

	return status == errSecSuccess;
}

BOOL MacRDPKeychainStorePassword(NSString *profileIdentifier, NSString *password)
{
	return MacRDPKeychainStore(profileIdentifier, password, NO);
}

BOOL MacRDPKeychainStorePasswordAllowingUI(NSString *profileIdentifier, NSString *password)
{
	return MacRDPKeychainStore(profileIdentifier, password, YES);
}

static NSString *MacRDPKeychainCopy(NSString *profileIdentifier, BOOL allowInteraction)
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return nil;

	for (NSUInteger attempt = 0; attempt < 2; attempt++)
	{
		NSMutableDictionary *query = [MacRDPKeychainQuery(profileIdentifier, attempt == 0, allowInteraction) mutableCopy];
		[query setObject:@YES forKey:(__bridge id)kSecReturnData];
		[query setObject:(__bridge id)kSecMatchLimitOne forKey:(__bridge id)kSecMatchLimit];

		CFTypeRef result = NULL;
		OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
		[query release];

		if (status == errSecSuccess && result)
		{
			NSData *passwordData = (NSData *)result;
			NSString *password = [[NSString alloc] initWithData:passwordData encoding:NSUTF8StringEncoding];
			CFRelease(result);
			return password;
		}

		if (result)
			CFRelease(result);
	}

	return nil;
}

NSString *MacRDPKeychainCopyPassword(NSString *profileIdentifier)
{
	return MacRDPKeychainCopy(profileIdentifier, NO);
}

NSString *MacRDPKeychainCopyPasswordAllowingUI(NSString *profileIdentifier)
{
	return MacRDPKeychainCopy(profileIdentifier, YES);
}

BOOL MacRDPKeychainHasPassword(NSString *profileIdentifier)
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return NO;

	for (NSUInteger attempt = 0; attempt < 2; attempt++)
	{
		NSMutableDictionary *query = [MacRDPKeychainQuery(profileIdentifier, attempt == 0, NO) mutableCopy];
		[query setObject:@YES forKey:(__bridge id)kSecReturnAttributes];
		[query setObject:(__bridge id)kSecMatchLimitOne forKey:(__bridge id)kSecMatchLimit];
		CFTypeRef result = NULL;
		OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
		[query release];
		if (result)
			CFRelease(result);
		if (status == errSecSuccess || status == errSecInteractionNotAllowed)
			return YES;
	}
	return NO;
}

void MacRDPKeychainDeletePassword(NSString *profileIdentifier)
{
	if (![profileIdentifier isKindOfClass:[NSString class]] || [profileIdentifier length] == 0)
		return;

	NSDictionary *protectedQuery = MacRDPKeychainQuery(profileIdentifier, YES, NO);
	NSDictionary *legacyQuery = MacRDPKeychainQuery(profileIdentifier, NO, NO);
	(void)SecItemDelete((__bridge CFDictionaryRef)protectedQuery);
	(void)SecItemDelete((__bridge CFDictionaryRef)legacyQuery);
}
