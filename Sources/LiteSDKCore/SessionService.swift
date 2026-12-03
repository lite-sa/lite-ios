import Foundation

/// Errors surfaced by the SDK's networking / session layer.
public enum LiteError: Error, LocalizedError {
    case invalidClientSecret
    case malformedSessionURL
    case http(status: Int, body: String?)
    case decoding(String)
    case transport(String)
    case cardNotConfigured
    case cardNotActive
    case applePayNotConfigured
    case applePayNotActive
    case threeDSInvalidURL
    case threeDSTimeout
    case fieldsIncomplete([CardElementType])
    case notStarted
    /// A payment on a tokenization session, which can save a card but has nothing to pay.
    case sessionTypeUnsupported
    /// A MOTO session. The mobile SDKs don't take them: create MOTO sessions for the web only.
    case motoUnsupported

    public var errorDescription: String? { customerSafeMessage }

    /// Merchant / poll diagnostics. Never includes HTTP bodies or decode payloads.
    public var merchantMessage: String {
        switch self {
        case .invalidClientSecret:   return "The client secret is not a valid session token."
        case .malformedSessionURL:   return "Could not build the session URL from the token issuer."
        case .http(let status, _):   return "Server returned HTTP \(status)."
        case .decoding:              return "Could not read the session response."
        case .transport(let detail): return "Network error: \(detail)"
        case .cardNotConfigured:     return "Card payments are not enabled for this session."
        case .cardNotActive:         return "Card payments are not active for this session."
        case .applePayNotConfigured: return "Apple Pay is not configured."
        case .applePayNotActive:     return "Apple Pay is not active."
        case .threeDSInvalidURL:     return "3DS challenge URL must use HTTPS."
        case .threeDSTimeout:        return "We could not verify this payment in time. Please try again."
        case .fieldsIncomplete:      return "Card details are incomplete."
        case .notStarted:            return "The SDK has not been started with a client secret."
        case .sessionTypeUnsupported: return "This is a tokenization session: it can save a card, but not pay."
        case .motoUnsupported:       return "MOTO sessions aren't supported on mobile."
        }
    }

    /// Customer-facing copy. Never includes HTTP bodies, decode payloads, or transport internals.
    public var customerSafeMessage: String {
        switch self {
        case .invalidClientSecret, .malformedSessionURL, .notStarted, .motoUnsupported:
            return "Checkout is unavailable. Please try again."
        case .http, .decoding:
            return "Something went wrong. Please try again."
        case .transport:
            return "We could not connect. Please check your connection and try again."
        case .cardNotConfigured, .cardNotActive:
            return "Card payments are unavailable. Please try a different payment method."
        case .applePayNotConfigured, .applePayNotActive:
            return "Apple Pay is unavailable. Please try a different payment method."
        case .threeDSInvalidURL:
            return "We could not verify this payment. Please try again."
        case .threeDSTimeout:
            return "We could not verify this payment in time. Please try again."
        case .fieldsIncomplete:
            return "Please complete your card details."
        case .sessionTypeUnsupported:
            return "Payment is unavailable for this checkout."
        }
    }

    /// First API `errors[0].code` when this is an HTTP error with a JSON body.
    public var apiErrorCode: String? {
        guard case .http(_, let body) = self else { return nil }
        return LiteAPIError.errorCode(fromHTTPBody: body)
    }
}

extension LiteError: CustomStringConvertible {
    /// `String(describing:)` must not dump HTTP bodies or decode detail.
    public var description: String {
        switch self {
        case .http(let status, _): return "Http(status=\(status))"
        case .decoding: return "Decoding()"
        case .transport: return "Transport()"
        case .invalidClientSecret: return "InvalidClientSecret"
        case .malformedSessionURL: return "MalformedSessionURL"
        case .cardNotConfigured: return "CardNotConfigured"
        case .cardNotActive: return "CardNotActive"
        case .applePayNotConfigured: return "ApplePayNotConfigured"
        case .applePayNotActive: return "ApplePayNotActive"
        case .threeDSInvalidURL: return "ThreeDSInvalidURL"
        case .threeDSTimeout: return "ThreeDSTimeout"
        case .fieldsIncomplete: return "FieldsIncomplete"
        case .notStarted: return "NotStarted"
        case .sessionTypeUnsupported: return "SessionTypeUnsupported"
        case .motoUnsupported: return "MotoUnsupported"
        }
    }
}

/// Fetches and decodes the checkout session from the `clientSecret` (the session JWT).
///
/// The `clientSecret` IS the raw JWT: its `iss`/`sessionId` claims determine the endpoint, and it
/// is sent as the `Authorization: Bearer` credential (matching the web SDK). Signature is not
/// verified locally (see `JWTDecoder`).
public enum SessionService {

    public struct StartedSession: Sendable {
        public let clientSecret: String
        public let claims: LiteJWTClaims
        public let endpoints: LiteEndpoints
        public let session: LiteCheckoutSession

        public init(clientSecret: String, claims: LiteJWTClaims, endpoints: LiteEndpoints, session: LiteCheckoutSession) {
            self.clientSecret = clientSecret
            self.claims = claims
            self.endpoints = endpoints
            self.session = session
        }
    }

    public static func fetchSession(
        clientSecret: String,
        urlSession: URLSession = .shared,
        logHandler: LiteRequestLogHandler? = nil
    ) async throws -> StartedSession {
        let claims: LiteJWTClaims
        do {
            claims = try JWTDecoder.decodeClaims(clientSecret)
        } catch {
            throw LiteError.invalidClientSecret
        }

        let endpoints = LiteEndpoints(iss: claims.iss)
        guard let url = endpoints.sessionURL(sessionId: claims.sessionId) else {
            throw LiteError.malformedSessionURL
        }

        let http = LiteHTTP(urlSession: urlSession, logHandler: logHandler)
        let session = try await http.get(
            urlString: url.absoluteString,
            bearer: clientSecret,
            as: LiteCheckoutSession.self
        )
        // Mobile doesn't take MOTO sessions; refuse before anything can pay or tokenize on one.
        guard session.processingType != "MOTO" else {
            throw LiteError.motoUnsupported
        }
        return StartedSession(
            clientSecret: clientSecret,
            claims: claims,
            endpoints: endpoints,
            session: session
        )
    }

    /// One GET of `_links.payment` (no poll). Used when the checkout session is already completed.
    package static func fetchPayment(
        started: StartedSession,
        urlSession: URLSession = .shared,
        logHandler: LiteRequestLogHandler? = nil
    ) async throws -> PaymentResponse {
        guard let payment = started.session.links.payment else {
            throw LiteError.sessionTypeUnsupported
        }
        let http = LiteHTTP(urlSession: urlSession, logHandler: logHandler)
        return try await http.get(
            urlString: payment.href,
            bearer: started.clientSecret,
            as: PaymentResponse.self
        )
    }

    /// After a session GET: `pending` → show the form; `failed` → error result;
    /// `completed` → GET `links.payment` once and map success to already-paid (Android A36).
    /// A tokenization session has no payment to read, so it always shows the form.
    package static func classifyOpenedCheckout(
        started: StartedSession,
        urlSession: URLSession = .shared,
        logHandler: LiteRequestLogHandler? = nil
    ) async throws -> OpenedCheckout {
        if started.session.isTokenization {
            return .showForm
        }
        switch CheckoutSessionStatus.fromWire(started.session.status) {
        case .pending:
            return .showForm
        case .failed:
            return .terminal(
                status: .failure,
                paymentId: nil,
                error: CheckoutSessionStatus.sessionFailedMessage
            )
        case .completed:
            let payment: PaymentResponse.Payment
            do {
                payment = try await fetchPayment(
                    started: started,
                    urlSession: urlSession,
                    logHandler: logHandler
                ).payment
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .terminal(
                    status: .failure,
                    paymentId: nil,
                    error: Self.openedCheckoutFailureMessage(error)
                )
            }
            if payment.status.operationStatus == .success {
                return .terminal(
                    status: .alreadyCompleted,
                    paymentId: payment.id,
                    error: CheckoutSessionStatus.alreadyCompletedMessage
                )
            }
            let paymentId = payment.id.isEmpty ? nil : payment.id
            guard payment.status.operationStatus == .failure else {
                return .terminal(
                    status: .failure,
                    paymentId: paymentId,
                    error: CheckoutSessionStatus.sessionFailedMessage
                )
            }
            // A declined payment: read it once more for the operations that say why, as the poll
            // does. `error` stays nil on a decline, as on a polled one.
            let operations = await failedPaymentOperations(
                started: started,
                paymentId: payment.id,
                urlSession: urlSession,
                logHandler: logHandler
            )
            return .terminal(
                status: .failure,
                paymentId: paymentId,
                error: payment.status == .unknown ? PaymentStatus.unknownStatusMessage : nil,
                operations: operations
            )
        }
    }

    /// The operations of a failed payment, or none when they can't be read: they only explain the
    /// failure, so reading them never changes the result.
    private static func failedPaymentOperations(
        started: StartedSession,
        paymentId: String,
        urlSession: URLSession,
        logHandler: LiteRequestLogHandler?
    ) async -> [PaymentOperation] {
        guard let payment = started.session.links.payment else { return [] }
        let http = LiteHTTP(urlSession: urlSession, logHandler: logHandler)
        let read = try? await http.get(
            urlString: PaymentResponse.withOperations(payment.href),
            bearer: started.clientSecret,
            as: PaymentResponse.self
        )
        guard let read, read.payment.id == paymentId else { return [] }
        return read.payment.operations ?? []
    }

    private static func openedCheckoutFailureMessage(_ error: Error) -> String {
        if let lite = error as? LiteError {
            return lite.customerSafeMessage
        }
        return (error as? LocalizedError)?.errorDescription ?? "Something went wrong. Please try again."
    }

    /// Re-fetch the session document from `_links.self` (used after `pay()` to refresh UI state).
    public static func refreshSession(
        started: StartedSession,
        urlSession: URLSession = .shared,
        logHandler: LiteRequestLogHandler? = nil
    ) async throws -> LiteCheckoutSession {
        let http = LiteHTTP(urlSession: urlSession, logHandler: logHandler)
        return try await http.get(
            urlString: started.session.links.selfLink.href,
            bearer: started.clientSecret,
            as: LiteCheckoutSession.self
        )
    }
}

/// Result of gating a fetched checkout session (Android `OpenedCheckout`).
package enum OpenedCheckout: Equatable {
    case showForm
    /// `operations` explain a declined payment; empty on any other result.
    case terminal(
        status: PaymentOperationStatus,
        paymentId: String?,
        error: String?,
        operations: [PaymentOperation] = []
    )
}
