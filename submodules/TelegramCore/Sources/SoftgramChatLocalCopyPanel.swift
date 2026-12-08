import Foundation
import Postbox

// Step D: pure view-model seams of the per-chat local copy quick-settings panel and of the notice under the chat
// title. See docs/contracts/step-d-chat-local-copy-panel.md. No UI, no strings shown to the user, no I/O: everything
// here is a deterministic function of its arguments, so tests can call it without a Postbox or the app bundle.
// The panel UI lives in SettingsUI (`softgramChatLocalCopySettingsController`); the notice in TelegramUI.

public enum SoftgramChatLocalCopyPanel {
    /// One "GB" of the size limit: binary gigabyte (2^30 bytes), as the size readout uses binary units too.
    public static let bytesPerGigabyte: Int64 = 1_073_741_824
    /// Size limit offered when the user switches the limit type to "size" without an earlier size limit.
    public static let defaultLimitBytes: Int64 = 5 * bytesPerGigabyte
    /// Preset size limits (in GB) offered by the panel's picker, ascending.
    public static let limitPresetGigabytes: [Int64] = [1, 2, 5, 10, 20, 50, 100]
    /// Largest size limit accepted from text input, in GB.
    public static let maximumLimitGigabytes: Double = 1_000_000

    public enum LimitType: Equatable, CaseIterable {
        case none
        case size
        case date
    }

    public struct KindRow: Equatable {
        public let kind: SoftgramChatLocalCopyAttachmentKind
        /// The policy's toggle for this kind.
        public let isSaved: Bool
        /// Bytes of this kind in the copy (ledger); 0 when absent.
        public let storedBytes: Int64

        public init(kind: SoftgramChatLocalCopyAttachmentKind, isSaved: Bool, storedBytes: Int64) {
            self.kind = kind
            self.isSaved = isSaved
            self.storedBytes = storedBytes
        }
    }

    /// The panel's reading of the backfill status.
    public enum BackfillState: Equatable {
        /// The copy is OFF: no history walk applies.
        case notApplicable
        /// Full mode, the walk has not started yet (no status or phase `idle`).
        case waiting
        case running
        case paused(reason: SoftgramChatLocalCopyBackfillStatus.PauseReason?, until: Int32?)
        case complete
        case failed(lastError: String?)
    }

    /// Why the copy cannot proceed; drives the notice under the chat title and the warning row of the panel.
    public enum Notice: Equatable {
        /// The device is low on free space (C1 status `lowDeviceSpace` or C2 pause `lowSpace`).
        case lowDeviceSpace
        /// The copy reached its size limit (C1 status `sizeLimitReached` or C2 pause `limitReached`).
        case sizeLimitReached
    }

    public struct ViewData: Equatable {
        public let mode: SoftgramChatLocalCopyMode
        public let limitType: LimitType
        /// Set only for `limitType == .size`.
        public let limitBytes: Int64?
        /// Set only for `limitType == .date`.
        public let limitDate: Int32?
        /// Every attachment kind, in `SoftgramChatLocalCopyAttachmentKind.allCases` order.
        public let kinds: [KindRow]
        public let pinnedOverride: Bool
        /// Ledger total (text + all kinds).
        public let totalBytes: Int64
        /// Ledger text and metadata bytes.
        public let textBytes: Int64
        /// `totalBytes / limitBytes` clamped to 0...1, only for a size limit greater than 0.
        public let limitUsage: Double?
        public let backfill: BackfillState
        /// From the backfill status, only while `backfill != .notApplicable`.
        public let messagesCaptured: Int64?
        public let oldestTimestamp: Int32?
        public let canRestartBackfill: Bool
        public let notice: Notice?
    }

    /// A user edit of the panel, applied with `apply(_:to:)`.
    public enum Edit: Equatable {
        case mode(SoftgramChatLocalCopyMode)
        /// Switches the limit type. Switching to the type already selected keeps the current value. Switching to `size`
        /// uses `fallbackBytes` (or `defaultLimitBytes` when it is not positive); to `date` uses `fallbackDate`.
        case limitType(LimitType, fallbackBytes: Int64, fallbackDate: Int32)
        /// Sets a size limit (and the size type). Ignored when `bytes <= 0`.
        case limitBytes(Int64)
        /// Sets a date limit (and the date type).
        case limitDate(Int32)
        case kind(SoftgramChatLocalCopyAttachmentKind, Bool)
        case pinnedOverride(Bool)
    }

    // MARK: - Eligibility

    /// Chats that can have a local copy (and so show the button): private chats, basic groups, channels/supergroups
    /// and secret chats. Not Saved Messages (the account's own peer) and no other namespace.
    public static func peerCanHaveCopy(peerId: PeerId, accountPeerId: PeerId) -> Bool {
        if peerId == accountPeerId {
            return false
        }
        switch peerId.namespace {
        case Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel, Namespaces.Peer.SecretChat:
            return true
        default:
            return false
        }
    }

    // MARK: - Mapping

    public static func limitType(_ limit: SoftgramChatLocalCopyLimit) -> LimitType {
        switch limit {
        case .none:
            return .none
        case .bytes:
            return .size
        case .fromDate:
            return .date
        }
    }

    public static func backfillState(mode: SoftgramChatLocalCopyMode, status: SoftgramChatLocalCopyBackfillStatus?) -> BackfillState {
        guard mode == .full else {
            return .notApplicable
        }
        guard let status else {
            return .waiting
        }
        switch status.phase {
        case .idle:
            return .waiting
        case .running:
            return .running
        case .paused:
            return .paused(reason: status.pauseReason, until: status.pausedUntil)
        case .complete:
            return .complete
        case .failed:
            return .failed(lastError: status.lastError)
        }
    }

    /// The notice decision (pure). Rules, in order:
    /// 1. Mode `off` -> nil (nothing is being recorded, nothing to warn about).
    /// 2. Low device space -> `.lowDeviceSpace` when the C1 space status reason is `lowDeviceSpace`, or (mode `full`
    ///    only) the backfill is `paused` with reason `lowSpace`.
    /// 3. Size limit -> `.sizeLimitReached` when the policy's limit is a size limit AND (the C1 reason is
    ///    `sizeLimitReached`, or (mode `full` only) the backfill is `paused` with reason `limitReached`). A stale
    ///    status left behind after the user switched to no limit / a date limit shows nothing.
    /// 4. Otherwise nil. Low space wins over the size limit when both hold.
    public static func notice(policy: SoftgramChatLocalCopyPolicy, spaceStatus: SoftgramChatLocalCopySpaceStatus, backfill: SoftgramChatLocalCopyBackfillStatus?) -> Notice? {
        let mode = policy.mode
        if mode == .off {
            return nil
        }
        var pauseReason: SoftgramChatLocalCopyBackfillStatus.PauseReason?
        if mode == .full, let backfill, backfill.phase == .paused {
            pauseReason = backfill.pauseReason
        }
        if spaceStatus.reason == .lowDeviceSpace || pauseReason == .lowSpace {
            return .lowDeviceSpace
        }
        if case .bytes = policy.limit, spaceStatus.reason == .sizeLimitReached || pauseReason == .limitReached {
            return .sizeLimitReached
        }
        return nil
    }

    public static func viewData(policy: SoftgramChatLocalCopyPolicy, ledger: SoftgramChatLocalCopyLedger, spaceStatus: SoftgramChatLocalCopySpaceStatus, backfill: SoftgramChatLocalCopyBackfillStatus?) -> ViewData {
        let mode = policy.mode
        var limitBytes: Int64?
        var limitDate: Int32?
        var limitUsage: Double?
        let totalBytes = ledger.totalBytes
        switch policy.limit {
        case .none:
            break
        case let .bytes(value):
            limitBytes = value
            if value > 0 {
                limitUsage = min(1.0, max(0.0, Double(totalBytes) / Double(value)))
            }
        case let .fromDate(value):
            limitDate = value
        }
        let kinds = SoftgramChatLocalCopyAttachmentKind.allCases.map { kind in
            return KindRow(kind: kind, isSaved: policy.saves(kind: kind), storedBytes: ledger.bytes(for: kind))
        }
        let backfillState = self.backfillState(mode: mode, status: backfill)
        let applies = backfillState != .notApplicable
        var canRestart = false
        switch backfillState {
        case .notApplicable, .running:
            canRestart = false
        case .waiting, .paused, .complete, .failed:
            canRestart = true
        }
        return ViewData(
            mode: mode,
            limitType: self.limitType(policy.limit),
            limitBytes: limitBytes,
            limitDate: limitDate,
            kinds: kinds,
            pinnedOverride: policy.pinnedOverride,
            totalBytes: totalBytes,
            textBytes: ledger.textBytes,
            limitUsage: limitUsage,
            backfill: backfillState,
            messagesCaptured: applies ? backfill?.messagesCaptured : nil,
            oldestTimestamp: applies ? backfill?.oldestTimestamp : nil,
            canRestartBackfill: canRestart,
            notice: self.notice(policy: policy, spaceStatus: spaceStatus, backfill: backfill)
        )
    }

    // MARK: - Edits

    public static func apply(_ edit: Edit, to policy: SoftgramChatLocalCopyPolicy) -> SoftgramChatLocalCopyPolicy {
        var result = policy
        switch edit {
        case let .mode(mode):
            result.mode = mode
        case let .limitType(type, fallbackBytes, fallbackDate):
            guard self.limitType(policy.limit) != type else {
                return result
            }
            switch type {
            case .none:
                result.limit = .none
            case .size:
                result.limit = .bytes(fallbackBytes > 0 ? fallbackBytes : self.defaultLimitBytes)
            case .date:
                result.limit = .fromDate(fallbackDate)
            }
        case let .limitBytes(bytes):
            if bytes > 0 {
                result.limit = .bytes(bytes)
            }
        case let .limitDate(date):
            result.limit = .fromDate(date)
        case let .kind(kind, value):
            switch kind {
            case .photo: result.savePhotos = value
            case .video: result.saveVideos = value
            case .file: result.saveFiles = value
            case .voiceOrRoundVideo: result.saveVoiceAndRoundVideo = value
            case .audio: result.saveAudio = value
            case .stickerOrGif: result.saveStickersAndGifs = value
            case .other: result.saveOther = value
            }
        case let .pinnedOverride(value):
            result.pinnedOverride = value
        }
        return result
    }

    // MARK: - Delete-for-companion selector (step J)

    /// What the "what to keep" screen offers when it is shown by a chat-level "Delete for Companion" (confirm context):
    /// the LIMIT of the copy only. There is deliberately NO case that saves nothing and NO "keep as is" case: the screen
    /// opens with the choice that matches the chat's current limit.
    public enum DeleteChoice: Equatable, CaseIterable {
        /// No limit.
        case everything
        /// Size limit (GB), the current one if the copy has one.
        case sizeLimit
        /// Limit from a date (inclusive).
        case fromDate
    }

    /// Telegram's public launch (2013-08-14 00:00 UTC): the earliest date the date picker offers.
    public static let datePickerMinimumTimestamp: Int32 = 1_376_438_400

    /// Whether the chat has an ACTIVE local copy right now (it is ON). A copy that was switched off (even one that still
    /// holds saved data) is not active.
    public static func hasActiveCopy(policy: SoftgramChatLocalCopyPolicy) -> Bool {
        return policy.mode != .off
    }

    /// The choices of the selector, top to bottom; always all three.
    public static func deleteChoices() -> [DeleteChoice] {
        return [.everything, .sizeLimit, .fromDate]
    }

    /// The choice that matches a limit: none -> everything, bytes -> sizeLimit, fromDate -> fromDate.
    public static func deleteChoice(for limit: SoftgramChatLocalCopyLimit) -> DeleteChoice {
        switch limit {
        case .none:
            return .everything
        case .bytes:
            return .sizeLimit
        case .fromDate:
            return .fromDate
        }
    }

    /// The preselected choice: the one matching the stored policy's current limit (a chat without a copy has the
    /// default policy, whose limit is none, so `everything`).
    public static func defaultDeleteChoice(storedPolicy: SoftgramChatLocalCopyPolicy) -> DeleteChoice {
        return self.deleteChoice(for: storedPolicy.limit)
    }

    /// The draft policy after the user selects `choice`. Attachment toggles and the pinned override of `draft` are kept;
    /// the mode is ALWAYS `.full` (ON) and the limit is decided by the choice:
    /// - `everything`: `.none`;
    /// - `sizeLimit`: the draft's size limit if it has a positive one, else the stored policy's, else `defaultLimitBytes`;
    /// - `fromDate`: `.fromDate(clampedFromDate(fromDate, now: now))` (the screen passes the date it shows: the stored
    ///   limit's date when the copy has one, else the default 30 days ago, else the date the user picked).
    /// The result's mode is never `.off`.
    public static func selectDeleteChoice(_ choice: DeleteChoice, draft: SoftgramChatLocalCopyPolicy, storedPolicy: SoftgramChatLocalCopyPolicy, fromDate: Int32, now: Int32) -> SoftgramChatLocalCopyPolicy {
        var result = draft
        result.mode = .full
        switch choice {
        case .everything:
            result.limit = .none
        case .sizeLimit:
            if case let .bytes(value) = draft.limit, value > 0 {
                result.limit = draft.limit
            } else if case let .bytes(value) = storedPolicy.limit, value > 0 {
                result.limit = storedPolicy.limit
            } else {
                result.limit = .bytes(self.defaultLimitBytes)
            }
        case .fromDate:
            result.limit = .fromDate(self.clampedFromDate(fromDate, now: now))
        }
        return result
    }

    /// Start of the local calendar day containing `timestamp`.
    public static func startOfDay(_ timestamp: Int32, calendar: Calendar = Calendar.current) -> Int32 {
        let start = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(timestamp)))
        return Int32(clamping: Int64(start.timeIntervalSince1970))
    }

    /// A date-limit value the screen may store: the start of its local day, not before `datePickerMinimumTimestamp`
    /// and not after the start of today (`now`). A date limit applies from that day onward, inclusive.
    public static func clampedFromDate(_ timestamp: Int32, now: Int32, calendar: Calendar = Calendar.current) -> Int32 {
        let day = self.startOfDay(timestamp, calendar: calendar)
        let today = self.startOfDay(now, calendar: calendar)
        return min(max(day, self.startOfDay(self.datePickerMinimumTimestamp, calendar: calendar)), today)
    }

    /// Date preselected for a date limit: the start of the day 30 days before `now`.
    public static func defaultFromDate(now: Int32, calendar: Calendar = Calendar.current) -> Int32 {
        return self.startOfDay(Int32(clamping: Int64(now) - 30 * 24 * 60 * 60), calendar: calendar)
    }

    // MARK: - Formatting (locale independent: "." decimal separator, English unit names)

    private static func trimmedDecimal(_ value: Double, maximumFractionDigits: Int) -> String {
        var text = String(format: "%.\(maximumFractionDigits)f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") {
                text.removeLast()
            }
            if text.hasSuffix(".") {
                text.removeLast()
            }
        }
        return text
    }

    /// Size readout in binary units: "0 B"; below 1024 "N B"; then KB, MB, GB, TB (each step 1024). Values below 10 of
    /// their unit keep one decimal ("1.5 MB", "2 MB" when the decimal is 0); 10 and more are rounded to an integer
    /// ("15 MB"). A value that rounds up to 1024 of its unit moves to the next unit ("1 MB", never "1024 KB").
    /// Negative input counts as 0.
    public static func formatBytes(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        if value < 1024 {
            return "\(value) B"
        }
        let units = ["KB", "MB", "GB", "TB"]
        var amount = Double(value) / 1024.0
        var index = 0
        while index < units.count - 1 {
            let rounded = amount < 10.0 ? (amount * 10.0).rounded() / 10.0 : amount.rounded()
            if rounded < 1024.0 {
                break
            }
            amount /= 1024.0
            index += 1
        }
        if amount < 10.0 {
            let rounded = (amount * 10.0).rounded() / 10.0
            if rounded < 10.0 {
                return "\(self.trimmedDecimal(rounded, maximumFractionDigits: 1)) \(units[index])"
            }
        }
        return "\(Int64(amount.rounded())) \(units[index])"
    }

    /// A size limit in GB, up to two decimals with trailing zeros removed: 5 GB -> "5 GB", 1.5 GB -> "1.5 GB",
    /// 0.25 GB -> "0.25 GB". Negative input counts as 0.
    public static func formatLimitGigabytes(_ bytes: Int64) -> String {
        let value = Double(max(0, bytes)) / Double(self.bytesPerGigabyte)
        return "\(self.trimmedDecimal(value, maximumFractionDigits: 2)) GB"
    }

    /// Parses a size limit typed by the user, in GB. Accepts surrounding spaces, "," or "." as the decimal separator
    /// and an optional case-insensitive "GB" suffix ("5", "1.5", "1,5 gb", " 10GB "). Returns the limit in bytes
    /// (rounded to the nearest byte), or nil when the text is not a number, is not greater than 0, rounds to 0 bytes,
    /// or exceeds `maximumLimitGigabytes`.
    public static func parseLimitGigabytes(_ text: String) -> Int64? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasSuffix("gb") {
            value = String(value.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        value = value.replacingOccurrences(of: ",", with: ".")
        guard !value.isEmpty, value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }), value.filter({ $0 == "." }).count <= 1, let number = Double(value), number.isFinite else {
            return nil
        }
        guard number > 0, number <= self.maximumLimitGigabytes else {
            return nil
        }
        let bytes = (number * Double(self.bytesPerGigabyte)).rounded()
        guard bytes >= 1 else {
            return nil
        }
        return Int64(bytes)
    }
}
