// ignore_for_file: unused_local_variable

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:medtermsv01/core/config/app_config.dart';
// lib/core/services/revenuecat_service.dart

import 'dart:io';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'package:medtermsv01/core/services/module_service.dart';

/// Handles all RevenueCat operations — initialization, offerings, purchase,
/// restore. Used for mobile IAP (iOS App Store + Google Play).
/// Web purchases are handled separately via LemonSqueezy + promo_screen.
class RevenueCatService {
  RevenueCatService._();

  // ---------------------------------------------------------------------------
  // Initialize
  // ---------------------------------------------------------------------------

  /// Call once in main.dart before runApp().
  /// Uses platform-specific API key from AppSecrets.
  static Future<void> initialize({required String userId}) async {
    await Purchases.setLogLevel(LogLevel.debug);

    final configuration = PurchasesConfiguration(
      Platform.isIOS
          ? AppConfig.instance.revenueCatAppleApiKey
          : AppConfig.instance.revenueCatGoogleApiKey,
    )..appUserID = userId;

    await Purchases.configure(configuration);
  }

  /// Update the RC user ID after sign in — links purchases to Supabase user.
  static Future<void> logIn(String userId) async {
    await Purchases.logIn(userId);
  }

  /// Reset RC to anonymous user on sign out.
  static Future<void> logOut() async {
    await Purchases.logOut();
  }

  // ---------------------------------------------------------------------------
  // Offerings
  // ---------------------------------------------------------------------------

  /// Fetch available offerings from RevenueCat.
  /// Returns null if no offerings are configured or network error.
  static Future<Offerings?> fetchOfferings() async {
    try {
      final offerings = await Purchases.getOfferings();
      // Debug — log what RC returns
      debugPrint('RC current offering: \${offerings.current?.identifier}');
      debugPrint('RC all offerings: \${offerings.all.keys.toList()}');
      if (offerings.current != null) {
        for (final p in offerings.current!.availablePackages) {
          debugPrint(
              'RC package: \${p.identifier} / product: \${p.storeProduct.identifier} / price: \${p.storeProduct.priceString}');
        }
      }
      return offerings;
    } catch (e) {
      debugPrint('RC fetchOfferings error: \$e');
      return null;
    }
  }

  /// Fetch a specific package by product identifier.
  /// Searches all offerings — current first, then all others.
  /// Matches on storeProduct.identifier OR package.identifier.
  static Future<Package?> fetchPackage(String productId) async {
    try {
      final offerings = await Purchases.getOfferings();

      // Search current offering first
      if (offerings.current != null) {
        for (final package in offerings.current!.availablePackages) {
          if (package.storeProduct.identifier == productId ||
              package.identifier == productId) {
            return package;
          }
        }
      }

      // Search all offerings
      for (final offering in offerings.all.values) {
        for (final package in offering.availablePackages) {
          if (package.storeProduct.identifier == productId ||
              package.identifier == productId) {
            return package;
          }
        }
      }

      // Last-resort fallback: default offering's lifetime package. Only
      // correct for apps with a single paid product — an exact productId
      // match above always wins, so this never masks a second paid product.
      return offerings.all['default']?.lifetime;
    } catch (e) {
      debugPrint('RC fetchPackage error: $e');
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Purchase
  // ---------------------------------------------------------------------------

  /// Purchase a package via RevenueCat.
  /// Returns [PurchaseOutcome.purchased] on a completed store transaction,
  /// [PurchaseOutcome.alreadyOwned] when the store says this account
  /// already owns the product, and [PurchaseOutcome.cancelled] when the user
  /// backs out. Throws [PlatformException] on any other store error — use
  /// [errorMessage] to turn it into something readable.
  ///
  /// After a successful purchase, the RC webhook fires → Supabase Edge
  /// Function → insertnewmodule. This is the *only* path that unlocks a
  /// paid module — see [ensureModuleUnlocked], which polls for it.
  static Future<PurchaseOutcome> purchasePackage(Package package) async {
    try {
      // purchases_flutter reports every failure as a PlatformException
      // whose code is a PurchasesErrorCode index — never a PurchasesError.
      await Purchases.purchase(PurchaseParams.package(package));
      return PurchaseOutcome.purchased;
    } on PlatformException catch (e) {
      final details = e.details?.toString() ?? '';
      final code = _errorCode(e);
      if (code == PurchasesErrorCode.purchaseCancelledError) {
        return PurchaseOutcome.cancelled;
      }
      if (code == PurchasesErrorCode.productAlreadyPurchasedError ||
          details.contains('ITEM_ALREADY_OWNED')) {
        return PurchaseOutcome.alreadyOwned;
      }
      rethrow;
    }
  }

  static PurchasesErrorCode? _errorCode(PlatformException e) {
    try {
      return PurchasesErrorHelper.getErrorCode(e);
    } catch (_) {
      return null; // non-numeric code — not a RevenueCat error
    }
  }

  /// A short, user-facing message for a store error thrown by the SDK.
  static String errorMessage(Object error) {
    if (error is PlatformException) {
      final message = error.message;
      if (message != null && message.isNotEmpty) return message;
    }
    return 'Something went wrong with the store. Please try again.';
  }

  /// Returns true if the current user already owns any product.
  /// On Android, calls restorePurchases() first to sync the Google Play
  /// account's purchase state into RevenueCat — catching the case where
  /// a new app user is on a device whose Google Play account already bought
  /// the product. On iOS, restorePurchases() can trigger an App Store
  /// sign-in prompt so we use the cached getCustomerInfo() instead.
  static Future<bool> isAlreadyPurchased() async {
    try {
      // Time-boxed so a slow store connection can't leave the purchase
      // sheet spinning — on timeout we fall through to the normal purchase
      // screen, and an "already owned" answer from the store is handled
      // there.
      final info = await (Platform.isAndroid
              ? Purchases.restorePurchases()
              : Purchases.getCustomerInfo())
          .timeout(const Duration(seconds: 10));
      return info.entitlements.active.isNotEmpty;
    } catch (e) {
      debugPrint('RC isAlreadyPurchased error: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Restore Purchases
  // ---------------------------------------------------------------------------

  /// Restore previously purchased products.
  /// Returns list of active entitlement identifiers.
  /// Throws on network/store error.
  static Future<List<String>> restorePurchases() async {
    final result = await Purchases.restorePurchases();
    return result.entitlements.active.keys.toList();
  }

  /// Check if user currently has an active entitlement for [entitlementId].
  static Future<bool> hasEntitlement(String entitlementId) async {
    try {
      final info = await Purchases.getCustomerInfo();
      return info.entitlements.active.containsKey(entitlementId);
    } catch (e) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Post-purchase module unlock confirmation
  // ---------------------------------------------------------------------------

  /// Called after a successful RC purchase.
  /// Polls until the revenuecat-webhook Edge Function has unlocked the module
  /// server-side, or [timeout] elapses. Returns true once the module is
  /// confirmed unlocked.
  ///
  /// There is deliberately no client-side fallback that unlocks the module
  /// directly — insertnewmodule now rejects paid-module inserts from
  /// anything but the service_role (i.e. the webhook), since the client
  /// can't be trusted to assert its own purchase actually happened.
  ///
  /// [isCancelled] is checked between polls so the caller can stop waiting
  /// (e.g. the user closed the purchase sheet).
  static Future<bool> ensureModuleUnlocked({
    required String userId,
    required int quizId,
    Duration timeout = const Duration(seconds: 20),
    Duration pollInterval = const Duration(seconds: 2),
    bool Function()? isCancelled,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final unlocked = await ModuleService.hasModule(
        userId: userId,
        quizId: quizId,
      );
      if (unlocked) return true;
      if (DateTime.now().isAfter(deadline)) return false;
      if (isCancelled?.call() ?? false) return false;
      await Future.delayed(pollInterval);
    }
  }
}

/// Result of [RevenueCatService.purchasePackage].
enum PurchaseOutcome { purchased, alreadyOwned, cancelled }
