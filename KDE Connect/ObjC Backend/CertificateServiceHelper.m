/*
 * SPDX-FileCopyrightText: 2021 Weixuan Xiao <veyx.shaw@gmail.com>
 *
 * SPDX-License-Identifier: GPL-2.0-only OR GPL-3.0-only OR LicenseRef-KDE-Accepted-GPL
 */

#import <Foundation/Foundation.h>

#import <Security/Security.h>
#import <Security/SecItem.h>
#import <Security/SecTrust.h>
#import <Security/CipherSuite.h>
#import <Security/SecIdentity.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonCryptor.h>

#include <openssl/pem.h>
#include <openssl/err.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>
#include <openssl/rsa.h>
#include <openssl/evp.h>
#include <openssl/provider.h>

#import "KDE_Connect-Swift.h"

@import os.log;

NSString* getSslError(void) {
    char buf[256];
    ERR_error_string_n(ERR_get_error(), buf, sizeof(buf));
    return [NSString stringWithUTF8String:buf];
}

OSStatus generateSecIdentityForUUID(NSString *uuid)
{
    os_log_t logger = os_log_create([NSString kdeConnectOSLogSubsystem].UTF8String,
                                    "CertificateService");
    
    // Force to remove the old identity, otherwise the new identity cannot be stored
#if !TARGET_OS_OSX
    NSDictionary *spec = @{(__bridge id)kSecClass: (id)kSecClassIdentity};
    SecItemDelete((__bridge CFDictionaryRef)spec);
#else
    // Removal for macOS is called in CertificateService.swift before this function call
#endif


    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_id(EVP_PKEY_EC, NULL);
    if (!pctx) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Generate EC Private Key failed to allocate context");
        return errSecAllocate;
    }
    
    if (EVP_PKEY_keygen_init(pctx) <= 0) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Generate EC Private Key failed to initialize context");
        EVP_PKEY_CTX_free(pctx);
        return errSecParam;
    }
    
    if (EVP_PKEY_CTX_set_ec_paramgen_curve_nid(pctx, NID_X9_62_prime256v1) <= 0) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Generate EC Private Key failed to set curve");
        EVP_PKEY_CTX_free(pctx);
        return errSecParam;
    }

    EVP_PKEY *pkey = EVP_PKEY_new();
    if (!pkey) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Generate EC Private Key failed to allocate private key");
        return errSecAllocate;
    }

    if (EVP_PKEY_keygen(pctx, &pkey) <= 0) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Generate EC Private Key failed to generate private key");
        EVP_PKEY_free(pkey);
        EVP_PKEY_CTX_free(pctx);
        return errSecParam;
    }

    EVP_PKEY_CTX_free(pctx);
    
    // Generate an X.509 cert
    X509 *x509;
    x509 = X509_new();

    const int x509version = 3;
    X509_set_version(x509, x509version - 1); // version is 0-indexed
    
    ASN1_INTEGER_set(X509_get_serialNumber(x509), 10);

    const long year = 31536000;
    X509_gmtime_adj(X509_get_notBefore(x509), -year);
    X509_gmtime_adj(X509_get_notAfter(x509), 10 * year);

    if (!X509_set_pubkey(x509, pkey)) {
        EVP_PKEY_free(pkey);
        @throw [[NSException alloc] initWithName:@"Fail set cert key" reason:getSslError() userInfo:nil];
    }

    X509_NAME *name;
    name = X509_get_subject_name(x509);

    X509_NAME_add_entry_by_txt(name, "OU", MBSTRING_ASC,    // OU = organisational unit
            (unsigned char *)"Kde connect", -1, -1, 0);
    X509_NAME_add_entry_by_txt(name, "O",  MBSTRING_ASC,    // O = organization
            (unsigned char *)"KDE", -1, -1, 0);
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,    // CN = common name is UUID
            (unsigned char *)[uuid UTF8String], -1, -1, 0);

    X509_set_subject_name(x509, name);
    X509_set_issuer_name(x509, name);
    
    if (!X509_sign(x509, pkey, EVP_sha512())) {
        EVP_PKEY_free(pkey);
        @throw [[NSException alloc] initWithName:@"Fail sign cert" reason:getSslError() userInfo:nil];
    }

    if (!X509_check_private_key(x509, pkey)) {
        EVP_PKEY_free(pkey);
        @throw [[NSException alloc] initWithName:@"Fail validate cert" reason:getSslError() userInfo:nil];
    }

    // Load algo and encryption components
    OpenSSL_add_all_algorithms();
    OpenSSL_add_all_ciphers();
    OpenSSL_add_all_digests();
    ERR_load_crypto_strings();

    // Create p12 format data
    PKCS12 *p12 = NULL;
#if TARGET_OS_OSX
    const char *p12Password = NULL;
#else
    const char *p12Password = "";
#endif
    
    if (@available(iOS 18.0, *)) {
        // This generation with default parameters was carried over from KDE Connect iOS 2018+
        p12 = PKCS12_create(/* password */ p12Password, /* name */ "KDE Connect", pkey, x509,
                            /* ca */ NULL, /* nid_key */ 0, /* nid_cert */ 0,
                            /* iter */ 0, /* mac_iter */ PKCS12_DEFAULT_ITER, /* keytype */ 0);
        if (!p12) {
            @throw [[NSException alloc] initWithName:@"Fail getP12File" reason:@"Error creating PKCS#12 structure (iOS 18+ parameters)" userInfo:nil];
        }
    } else { // if iOS version is 17 and below
        // Why we need to use OpenSSL legacy providers: https://developer.apple.com/forums/thread/723242?answerId=748776022#748776022
        // Otherwise <=iOS 17 will not work with OpenSSL v3
        OSSL_PROVIDER *legacyProvider = OSSL_PROVIDER_load(NULL, "legacy");
        OSSL_PROVIDER *defaultProvider = OSSL_PROVIDER_load(NULL, "default");
        
        if (!legacyProvider) {
            os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Failed to load OpenSSL legacy provider — PKCS12 import will fail on iOS ≤17");
        }
            
        // Create p12 format data using legacy algorithms rather than defaults for OpenSSL v3
        p12 = PKCS12_create_ex(p12Password, "KDE Connect", pkey, x509,
                               /* ca */ NULL,
                               NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
                               NID_pbe_WithSHA1And40BitRC2_CBC,
                               PKCS12_DEFAULT_ITER, /* mac_iter */ -1, /* keytype */ 0,
                               /* libctx */ NULL, /* propq */ NULL);
            
            if (!p12) {
                OSSL_PROVIDER_unload(legacyProvider);
                OSSL_PROVIDER_unload(defaultProvider);
                @throw [[NSException alloc] initWithName:@"Fail getP12File" reason:@"Error creating PKCS#12 structure (iOS <=17 parameters with OpenSSL legacy modules)" userInfo:nil];
            }
            
            // Explicitly set SHA-1 MAC (this is a iOS <=17 OpenSSL legacy modules exclusive step)
            if (1 != PKCS12_set_mac(p12, p12Password, -1, NULL, 0, PKCS12_DEFAULT_ITER, EVP_sha1())) {
                os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Failed to set P12 MAC (iOS <=17 OpenSSL Legacy exclusive step: %@", getSslError());
            }
            
            OSSL_PROVIDER_unload(legacyProvider);
            OSSL_PROVIDER_unload(defaultProvider);
    }

    // Write into `tmp/rsaPrivate.p12`
    NSString *tempDictionary = NSTemporaryDirectory();
    NSString *p12FilePath = NULL;
    p12FilePath = [tempDictionary stringByAppendingString:@"/rsaPrivate.p12"];
    if (![[NSFileManager defaultManager] createFileAtPath:p12FilePath contents:nil attributes:nil])
    {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Error creating file for P12");
        EVP_PKEY_free(pkey);
        @throw [[NSException alloc] initWithName:@"Fail getP12File" reason:@"Fail Error creating file for P12" userInfo:nil];
    }

    // Get a FILE struct for the P12 file
    NSFileHandle *outputFileHandle = [NSFileHandle fileHandleForWritingAtPath:p12FilePath];
    FILE *p12File = fdopen([outputFileHandle fileDescriptor], "w");

    i2d_PKCS12_fp(p12File, p12);
    PKCS12_free(p12);
    fclose(p12File);
    [outputFileHandle closeFile];
    EVP_PKEY_free(pkey);
    
    // Read as NSData
    NSData *p12Data = [NSData dataWithContentsOfFile:p12FilePath];
    
    NSMutableDictionary *options = [[NSMutableDictionary alloc] init];
    [options setObject:@"" forKey:(id)kSecImportExportPassphrase];  // No password

    CFArrayRef items = CFArrayCreate(NULL, 0, 0, NULL);
    OSStatus securityError = SecPKCS12Import((CFDataRef) p12Data,
                                             (CFDictionaryRef)options, &items);
#if !TARGET_OS_OSX
    if (securityError != noErr || CFArrayGetCount(items) == 0) {
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "SecPKCS12Import failed with %d", (int)securityError);
        [[NSFileManager defaultManager] removeItemAtPath:p12FilePath error:nil];
        return securityError != noErr ? securityError : errSecItemNotFound;
    }

    CFDictionaryRef identityDict = CFArrayGetValueAtIndex(items, 0);

    SecIdentityRef identityApp = (SecIdentityRef)CFDictionaryGetValue(identityDict,
                                                                      kSecImportItemIdentity);

    NSDictionary* addQuery = @{
        (id)kSecValueRef:   (__bridge id)identityApp,
        // Do not use the sec class when adding, adding an identity will add key, cert and the identity
        // (id)kSecClass:      (id)kSecClassIdentity,
        (id)kSecAttrLabel:  (id)uuid,
    };
    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
    if (status != errSecSuccess) {
        // Handle the error
        os_log_with_type(logger, OS_LOG_TYPE_FAULT, "Error %d", status);
        return status;
    }
#endif

    // Delete the temp file
    [[NSFileManager defaultManager] removeItemAtPath:p12FilePath error:nil];

#if !TARGET_OS_OSX
    return noErr;
#else
    return securityError;
#endif
}

NSData* getPublicKeyDERFromCertificate(SecCertificateRef certificate) {
    CFDataRef certificateData = SecCertificateCopyData(certificate);
    const uint8_t *certBytes = CFDataGetBytePtr(certificateData);
    long certLength = CFDataGetLength(certificateData);

    const unsigned char *p = certBytes;
    X509 *x509 = d2i_X509(NULL, &p, certLength);
    CFRelease(certificateData);

    if (x509 == NULL) {
        return nil;
    }

    EVP_PKEY *pkey = X509_get_pubkey(x509);
    if (pkey == NULL) {
        X509_free(x509);
        return nil;
    }
    
    unsigned char *spkiDataPointer = NULL;
    int spkiLength = i2d_PUBKEY(pkey, &spkiDataPointer);

    NSData *spkiData = nil;
    if (spkiLength > 0 && spkiDataPointer != NULL) {
        spkiData = [NSData dataWithBytes:spkiDataPointer length:spkiLength];
        OPENSSL_free(spkiDataPointer);
    }

    X509_free(x509);
    EVP_PKEY_free(pkey);
    
    return spkiData;
}

#if TARGET_OS_OSX
NSString* extractSecCertificateDigest(SecCertificateRef certificate) {
    // https://stackoverflow.com/questions/63350518/how-can-i-translate-seccertificateref-cert-object-to-openssls-x509-certificate
    // https://stackoverflow.com/questions/8850524/seccertificateref-how-to-get-the-certificate-information
    // https://stackoverflow.com/questions/15175917/free-string-returned-by-x509-name-oneline
    NSData *certData = (__bridge NSData *) SecCertificateCopyData(certificate);
    const unsigned char *certDataBytes = (const unsigned char *)[certData bytes];
    X509 *certX509 = d2i_X509(NULL, &certDataBytes, [certData length]);
    char *buffer = calloc(8192, 1);
    X509_NAME_oneline(X509_get_subject_name(certX509), buffer, 8192);
    NSString *digest = [NSString stringWithUTF8String:buffer];
    return digest;
}
#endif

// Returns NO if the certificate can't be parsed, is expired or is not valid yet
BOOL isCertificateCurrentlyValid(SecCertificateRef certificate) {
    CFDataRef certificateData = SecCertificateCopyData(certificate);
    const unsigned char *p = CFDataGetBytePtr(certificateData);
    X509 *x509 = d2i_X509(NULL, &p, CFDataGetLength(certificateData));
    CFRelease(certificateData);

    if (x509 == NULL) {
        return NO;
    }

    // X509_cmp_current_time returns 0 on error, <0 if before now and >0 if after now
    BOOL isValid = X509_cmp_current_time(X509_get0_notBefore(x509)) < 0
                && X509_cmp_current_time(X509_get0_notAfter(x509)) > 0;
    X509_free(x509);
    return isValid;
}
