#if canImport(UIKit) && canImport(PassKit)
import Foundation
import PassKit
import SwiftUI
import UIKit
import LiteSDKCore

/// Native counterpart of web `ApplePayButton` (`packages/sdk/src/elements/apple-pay/index.ts`).
///
/// Renders only when the session has `payment_methods.applePay.status == ACTIVE` **and**
/// `PKPaymentAuthorizationController.canMakePayments()` (web: `ApplePaySession.canMakePayments()`).
/// Owns its own payment flow — do not route Apple Pay through `lite.pay()`.
///
/// On a tokenization session the sheet saves the card instead of paying, and reports it through
/// `onTokenize`. Without `onTokenize` the button does not render there, as before tokenization.
public struct LiteApplePayButton: View {
    @ObservedObject private var lite: Lite
    private let buttonType: PKPaymentButtonType
    private let buttonStyle: PKPaymentButtonStyle
    private let onResult: (Lite.PayResult) -> Void
    private let onTokenize: ((TokenizeResult) -> Void)?

    public init(
        _ lite: Lite,
        type: PKPaymentButtonType = .buy,
        style: PKPaymentButtonStyle = .black,
        onResult: @escaping (Lite.PayResult) -> Void,
        onTokenize: ((TokenizeResult) -> Void)? = nil
    ) {
        self.lite = lite
        self.buttonType = type
        self.buttonStyle = style
        self.onResult = onResult
        self.onTokenize = onTokenize
    }

    public var body: some View {
        // Web `mount()` silently no-ops when `isAvailable()` is false.
        if Self.renders(
            applePayAvailable: lite.isApplePayAvailable,
            isTokenization: lite.session?.isTokenization == true,
            savesCards: onTokenize != nil
        ) {
            ApplePayButtonRepresentable(
                lite: lite,
                buttonType: buttonType,
                buttonStyle: buttonStyle,
                onResult: onResult,
                onTokenize: onTokenize
            )
            .frame(maxWidth: .infinity)
            .frame(height: LiteTheme.expressButtonHeight)
            .clipShape(RoundedRectangle(cornerRadius: LiteTheme.Radii.express, style: .continuous))
        }
    }
}

extension LiteApplePayButton {
    /// Whether the button shows. On a tokenization session it can only save a card, so it shows
    /// there only for a merchant listening with `onTokenize`; without one it stays hidden, as it was
    /// before Apple Pay could save cards.
    static func renders(applePayAvailable: Bool, isTokenization: Bool, savesCards: Bool) -> Bool {
        guard applePayAvailable else { return false }
        return !isTokenization || savesCards
    }
}

// MARK: - UIKit bridge

private struct ApplePayButtonRepresentable: UIViewRepresentable {
    let lite: Lite
    let buttonType: PKPaymentButtonType
    let buttonStyle: PKPaymentButtonStyle
    let onResult: (Lite.PayResult) -> Void
    let onTokenize: ((TokenizeResult) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(lite: lite, onResult: onResult, onTokenize: onTokenize)
    }

    func makeUIView(context: Context) -> PKPaymentButton {
        let button = PKPaymentButton(paymentButtonType: buttonType, paymentButtonStyle: buttonStyle)
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped), for: .touchUpInside)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.cornerRadius = LiteTheme.Radii.express
        return button
    }

    func updateUIView(_ uiView: PKPaymentButton, context: Context) {
        context.coordinator.lite = lite
        context.coordinator.onResult = onResult
        context.coordinator.onTokenize = onTokenize
        uiView.cornerRadius = LiteTheme.Radii.express
    }

    final class Coordinator: NSObject, PKPaymentAuthorizationControllerDelegate {
        var lite: Lite
        var onResult: (Lite.PayResult) -> Void
        var onTokenize: ((TokenizeResult) -> Void)?
        private var controller: PKPaymentAuthorizationController?
        /// Whether the open sheet saves the card (a tokenization session) rather than paying.
        private var savesCard = false
        /// The session the open sheet was opened for. A card it authorizes is saved only to that one,
        /// not to a session `start(clientSecret:)` put in its place while the sheet was up.
        private var sheetSessionId: String?
        /// Resumed from `didFinish` after PassKit dismisses — poll/3DS must not start while the sheet is up.
        /// One per authorization: after a failure the sheet stays open and the customer can try again,
        /// so several may wait for the same dismissal.
        private var passKitDidFinish = false
        private var passKitFinishWaiters: [CheckedContinuation<Void, Never>] = []
        /// Counts the open sheet's authorizations. Each waits for the sheet to close, but only the
        /// latest reports: an earlier one was superseded by the customer trying again.
        private var authorizations = 0

        init(
            lite: Lite,
            onResult: @escaping (Lite.PayResult) -> Void,
            onTokenize: ((TokenizeResult) -> Void)?
        ) {
            self.lite = lite
            self.onResult = onResult
            self.onTokenize = onTokenize
        }

        @objc func tapped() {
            guard controller == nil else { return }
            Task { @MainActor in
                // A tokenization session has nothing to pay: the sheet saves the card, for a merchant
                // listening with `onTokenize`. Without one, refuse before the Apple Pay sheet opens.
                savesCard = lite.session?.isTokenization == true
                sheetSessionId = lite.session?.id
                if savesCard, onTokenize == nil, let refusal = lite.paymentUIRefusal {
                    onResult(refusal)
                    return
                }
                do {
                    let request = try makePaymentRequest()
                    let controller = PKPaymentAuthorizationController(paymentRequest: request)
                    controller.delegate = self
                    self.controller = controller
                    self.passKitDidFinish = false
                    self.passKitFinishWaiters = []
                    self.authorizations = 0
                    let presented = await controller.present()
                    if !presented {
                        reportFailure("Unable to present Apple Pay")
                        self.controller = nil
                    }
                } catch {
                    reportFailure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
        }

        /// The sheet never opened. In save mode that is a save that failed, so it goes to `onTokenize`
        /// as the merchant listening there expects; otherwise it is a payment that failed.
        private func reportFailure(_ message: String) {
            if savesCard, let onTokenize {
                onTokenize(TokenizeResult(status: .failure, error: message, errorCode: TokenizeErrorCode.tokenizeFailed))
                return
            }
            onResult(Lite.PayResult(status: .failure, paymentId: nil, error: message))
        }

        /// Mirrors web `paymentMethodConfig` + `buildApplePayRequest`.
        @MainActor
        private func makePaymentRequest() throws -> PKPaymentRequest {
            guard let session = lite.session,
                  let method = session.paymentMethods.applePay
            else {
                throw LiteError.applePayNotConfigured
            }
            guard method.status == .active else {
                throw LiteError.applePayNotActive
            }

            // Web throws if dependencies / merchant_identifier are missing.
            guard let merchantId = method.dependencies?.merchantIdentifier, !merchantId.isEmpty else {
                throw LiteError.applePayNotConfigured
            }

            // Web `buildApplePayRequest` defaults (applied when config fields are missing):
            //   countryCode ?? 'SA'
            //   merchantCapabilities ?? ['supports3DS','supportsCredit','supportsDebit']
            //   supportedNetworks ?? ['amex','discover','masterCard','visa','mada']
            //   total.label = 'Total', amount = session.amount / 100
            let config = method.config
            let countryCode = (config?.countryCode).flatMap { $0.isEmpty ? nil : $0 } ?? "SA"
            let capabilityStrings = (config?.merchantCapabilities).flatMap { $0.isEmpty ? nil : $0 }
                ?? ["supports3DS", "supportsCredit", "supportsDebit"]
            let networkStrings = ApplePayConfig.resolveSupportedNetworks(
                applePayNetworks: config?.supportedNetworks,
                cardNetworks: session.paymentMethods.card?.networks
            )

            let networks = Self.paymentNetworks(from: networkStrings)
            guard !networks.isEmpty else {
                throw LiteError.applePayNotConfigured
            }

            let request = PKPaymentRequest()
            request.merchantIdentifier = merchantId
            request.countryCode = countryCode
            request.supportedNetworks = networks
            request.merchantCapabilities = Self.merchantCapabilities(from: capabilityStrings)

            if session.isTokenization {
                // Nothing is due: the sheet only saves the card.
                request.currencyCode = Self.saveCardCurrency
                request.paymentSummaryItems = [Self.saveCardSummaryItem()]
                return request
            }

            guard let amount = session.amount, let currency = session.currency else {
                throw LiteError.sessionTypeUnsupported
            }
            request.currencyCode = currency
            request.paymentSummaryItems = [
                PKPaymentSummaryItem(
                    label: "Total",
                    amount: NSDecimalNumber(decimal: ApplePayConfig.majorUnitAmount(minorUnits: amount)),
                    type: .final
                )
            ]
            return request
        }

        /// A tokenization session has no currency; the sheet still needs one.
        static let saveCardCurrency = "SAR"

        /// What the sheet shows on a tokenization session, which has no amount: nothing due now, the
        /// way Apple asks a sheet that only adds a card to show it.
        static func saveCardSummaryItem() -> PKPaymentSummaryItem {
            PKPaymentSummaryItem(label: "Save card", amount: .zero, type: .pending)
        }

        static func paymentNetworks(from raw: [String]) -> [PKPaymentNetwork] {
            ApplePayConfig.networks(from: raw).compactMap { PKPaymentNetwork($0) }
        }

        static func merchantCapabilities(from raw: [String]) -> PKMerchantCapability {
            let parsed = ApplePayConfig.capabilities(from: raw)
            var caps = PKMerchantCapability()
            if parsed.isEmpty {
                return [.threeDSecure, .credit, .debit]
            }
            for cap in parsed {
                switch cap {
                case .threeDSecure: caps.insert(.threeDSecure)
                case .credit: caps.insert(.credit)
                case .debit: caps.insert(.debit)
                case .emv: caps.insert(.emv)
                }
            }
            return caps
        }

        // MARK: PKPaymentAuthorizationControllerDelegate

        func paymentAuthorizationControllerDidFinish(_ controller: PKPaymentAuthorizationController) {
            // PassKit requires dismiss here. Resume the authorize waiter so poll/3DS can start
            // after the system sheet is gone — do not emit Lite's result yet.
            controller.dismiss { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.controller = nil
                    self.passKitDidFinish = true
                    let waiters = self.passKitFinishWaiters
                    self.passKitFinishWaiters = []
                    waiters.forEach { $0.resume() }
                }
            }
        }

        func paymentAuthorizationController(
            _: PKPaymentAuthorizationController,
            didAuthorizePayment payment: PKPayment,
            handler completion: @escaping (PKPaymentAuthorizationResult) -> Void
        ) {
            Task { @MainActor in
                authorizations += 1
                let attempt = authorizations
                if savesCard {
                    await saveCard(payment, attempt: attempt, completion: completion)
                    return
                }
                do {
                    // Web: `JSON.stringify(event.payment.token)` → createInstrument('applePay', …) → pay()
                    let tokenJSON = try Self.tokenJSON(from: payment)
                    let result = await lite.payWithApplePay(tokenJSON: tokenJSON) { passKitSuccess in
                        completion(PKPaymentAuthorizationResult(
                            status: passKitSuccess ? .success : .failure,
                            errors: nil
                        ))
                        await self.waitUntilPassKitFinished()
                    }
                    if self.isLatest(attempt) { self.onResult(result) }
                } catch {
                    completion(PKPaymentAuthorizationResult(status: .failure, errors: nil))
                    await self.waitUntilPassKitFinished()
                    guard self.isLatest(attempt) else { return }
                    self.onResult(Lite.PayResult(
                        status: .failure,
                        paymentId: nil,
                        error: error.localizedDescription
                    ))
                }
            }
        }

        /// Whether `attempt` is the sheet's last authorization, the one whose result the merchant gets.
        private func isLatest(_ attempt: Int) -> Bool {
            attempt == authorizations
        }

        /// Saves the card the sheet authorized, closes the sheet with the outcome, then reports it once
        /// the sheet is gone, unless the customer tried again since. Nothing is paid.
        @MainActor
        private func saveCard(
            _ payment: PKPayment,
            attempt: Int,
            completion: @escaping (PKPaymentAuthorizationResult) -> Void
        ) async {
            let result: TokenizeResult
            do {
                if lite.session?.id != sheetSessionId {
                    result = TokenizeResult(
                        status: .failure,
                        error: "The session changed while the Apple Pay sheet was open.",
                        errorCode: TokenizeErrorCode.tokenizeFailed
                    )
                } else {
                    result = await lite.tokenizeWithApplePay(tokenJSON: try Self.tokenJSON(from: payment))
                }
            } catch {
                result = TokenizeResult(
                    status: .failure,
                    error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                    errorCode: TokenizeErrorCode.tokenizeFailed
                )
            }
            completion(PKPaymentAuthorizationResult(status: result.isSuccess ? .success : .failure, errors: nil))
            await waitUntilPassKitFinished()
            if isLatest(attempt) { onTokenize?(result) }
        }

        private func waitUntilPassKitFinished() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if passKitDidFinish {
                    cont.resume()
                } else {
                    passKitFinishWaiters.append(cont)
                }
            }
        }

        /// Serialize `PKPayment.token` into the Apple Pay JS token shape
        /// (`paymentData` + `paymentMethod` + `transactionIdentifier`).
        ///
        /// Web does `JSON.stringify(event.payment.token)`. On device, `paymentData` is JSON;
        /// on Simulator it is often empty or plaintext — never fail the whole pay on that alone.
        static func tokenJSON(from payment: PKPayment) throws -> String {
            let token: [String: Any] = [
                "paymentData": Self.paymentDataValue(from: payment.token.paymentData),
                "paymentMethod": [
                    "displayName": payment.token.paymentMethod.displayName ?? "",
                    "network": payment.token.paymentMethod.network?.rawValue ?? "",
                    "type": Self.methodTypeString(payment.token.paymentMethod.type),
                ],
                "transactionIdentifier": payment.token.transactionIdentifier,
            ]

            let data = try JSONSerialization.data(withJSONObject: token)
            guard let json = String(data: data, encoding: .utf8) else {
                throw LiteError.decoding("Could not encode Apple Pay token as UTF-8 JSON.")
            }
            return json
        }

        /// PassKit `paymentData` is usually a JSON object. Simulator may return empty Data or
        /// non-JSON bytes — mirror a usable value instead of throwing Cocoa's format error.
        static func paymentDataValue(from data: Data) -> Any {
            if data.isEmpty {
                return [String: Any]()
            }
            if let object = try? JSONSerialization.jsonObject(with: data) {
                return object
            }
            if let string = String(data: data, encoding: .utf8) {
                return string
            }
            return data.base64EncodedString()
        }

        static func methodTypeString(_ type: PKPaymentMethodType) -> String {
            switch type {
            case .debit: return "debit"
            case .credit: return "credit"
            case .prepaid: return "prepaid"
            case .store: return "store"
            case .eMoney: return "eMoney"
            case .unknown: return "unknown"
            @unknown default: return "unknown"
            }
        }
    }
}

extension PKPaymentNetwork {
    init?(_ network: ApplePayConfig.Network) {
        switch network {
        case .visa: self = .visa
        case .masterCard: self = .masterCard
        case .amex: self = .amex
        case .discover: self = .discover
        case .mada: self = .mada
        }
    }
}

#endif
