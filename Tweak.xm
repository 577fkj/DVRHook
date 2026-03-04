#import <Foundation/Foundation.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>

static NSString * const kStudioProductID =
    @"com.blackmagicdesign.DaVinciResolve.iPadStudio";

@interface DVRFakeProduct : NSObject
@end
@implementation DVRFakeProduct
- (NSString *)productIdentifier    { return kStudioProductID; }
- (NSString *)localizedTitle       { return @"DaVinci Resolve Studio"; }
- (NSString *)localizedDescription { return @"DaVinci Resolve Studio"; }
- (NSDecimalNumber *)price         { return [NSDecimalNumber zero]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (!sig) sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
    return sig;
}
- (void)forwardInvocation:(NSInvocation *)inv {
    NSLog(@"[DVRHook] DVRFakeProduct: ignoring -%@",
          NSStringFromSelector(inv.selector));
}
@end

@interface DVRFakePayment : NSObject
@end
@implementation DVRFakePayment
- (NSString *)productIdentifier { return kStudioProductID; }
- (NSArray  *)downloads         { return @[]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (!sig) sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
    return sig;
}
- (void)forwardInvocation:(NSInvocation *)inv {
    NSLog(@"[DVRHook] DVRFakePayment: ignoring -%@",
          NSStringFromSelector(inv.selector));
}
@end

@interface DVRFakeTransaction : NSObject
@end
@implementation DVRFakeTransaction
- (NSUInteger)transactionState {
    return 1; // SKPaymentTransactionStatePurchased
}
- (DVRFakePayment *)payment {
    static DVRFakePayment *p;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ p = [DVRFakePayment new]; });
    return p;
}
- (id)error            { return nil; }
- (NSArray *)downloads { return @[]; }

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [super methodSignatureForSelector:sel];
    if (!sig) sig = [NSMethodSignature signatureWithObjCTypes:"v@:"];
    return sig;
}
- (void)forwardInvocation:(NSInvocation *)inv {
    NSLog(@"[DVRHook] DVRFakeTransaction: ignoring -%@",
          NSStringFromSelector(inv.selector));
}
@end

@interface IAPProductsHelper : NSObject
+ (instancetype)globalInstance;
- (id)productForIdentifier:(NSString *)ident;
@end

@interface IAPPaymentsHelper : NSObject
+ (instancetype)globalInstance;
- (void)paymentQueue:(SKPaymentQueue *)q updatedTransactions:(NSArray *)txs;
@end

@interface IAPReceiptValidatorHelper : NSObject
+ (instancetype)globalInstance;
- (NSURL *)GetReceiptURL;
- (void)initWithAppStoreReceiptURL;
@end

static NSString *dvr_dummyReceiptPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"dvr_receipt"];
}

%hook IAPPaymentsHelper

- (void)setM_UIObserverBlock:(id)block {
    %orig;
    if (!block) return;

    NSLog(@"[DVRHook] setM_UIObserverBlock: fired → injecting fake Studio tx");

    __weak IAPPaymentsHelper *weakHelper = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        IAPPaymentsHelper *h = weakHelper;
        if (!h) h = [NSClassFromString(@"IAPPaymentsHelper")
                     performSelector:@selector(globalInstance)];
        DVRFakeTransaction *tx = [DVRFakeTransaction new];
        [h paymentQueue:nil updatedTransactions:@[tx]];
    });
}

%end

%hook IAPReceiptValidatorHelper

- (NSURL *)GetReceiptURL {
    return [NSURL fileURLWithPath:dvr_dummyReceiptPath()];
}

- (void)initWithAppStoreReceiptURL {
    // Do NOT call %orig — the real implementation would fopen our dummy file
    // and fail PKCS#7 validation, returning early without touching the list.
    //
    // Use ObjC runtime to find m_InAppPurchases at run time.
    Ivar ivar = class_getInstanceVariable(object_getClass(self), "m_InAppPurchases");
    if (!ivar) {
        NSLog(@"[DVRHook] initWithAppStoreReceiptURL: m_InAppPurchases ivar not found");
        return;
    }
    ptrdiff_t off = ivar_getOffset(ivar);

    // sentinel = base of the std::list<> embedded in the object
    // layout: { void*prev, void*next, size_t count }
    void **sentinel = (void **)((uint8_t *)(__bridge void *)self + off);

    // Guard: only inject once per singleton lifetime
    if ((uintptr_t)sentinel[2] > 0) {
        NSLog(@"[DVRHook] initWithAppStoreReceiptURL: already injected (%lu items)",
              (uintptr_t)sentinel[2]);
        return;
    }

    // Allocate a zero-filled list node (88 bytes)
    void **node = (void **)calloc(0x58, 1);
    node[0] = sentinel;                           // prev  = sentinel
    node[1] = sentinel;                           // next  = sentinel
    // ProductData[0] = NSString* productIdentifier (at node offset +16)
    CFRetain((__bridge CFTypeRef)kStudioProductID);
    node[2] = (__bridge void *)kStudioProductID;

    // Link into list (single-element circular list)
    sentinel[0] = node;    // sentinel.prev = node
    sentinel[1] = node;    // sentinel.next = node
    sentinel[2] = (void *)1UL; // count = 1

    NSLog(@"[DVRHook] initWithAppStoreReceiptURL: injected Studio node "
          @"→ GetPurchasedProducts will return it → setter(0) fires");
}

- (BOOL)VerifyReceiptWithAppleServer:(void *)outList {
    NSLog(@"[DVRHook] VerifyReceiptWithAppleServer → YES");
    return YES;
}

%end

%hook IAPProductsHelper

- (id)productForIdentifier:(NSString *)ident {
    if ([ident isEqualToString:kStudioProductID]) {
        NSLog(@"[DVRHook] productForIdentifier: Studio → DVRFakeProduct");
        static DVRFakeProduct *fake;
        static dispatch_once_t t;
        dispatch_once(&t, ^{ fake = [DVRFakeProduct new]; });
        return fake;
    }
    return %orig;
}

%end

%ctor {
    NSLog(@"[DVRHook] loaded");
    NSString *path = dvr_dummyReceiptPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        NSError *err = nil;
        BOOL ok = [@"dvr" writeToFile:path
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:&err];
        NSLog(@"[DVRHook] created dummy receipt: %d  err=%@", (int)ok, err);
    }
}
