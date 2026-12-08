import UIKit
import AccountContext
import Display
import ItemListUI
import ItemListDatePickerItem
import LocalizedPeerData
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramStringFormatting

// Step D: per-chat local copy quick settings ("what to keep"), opened from the chat info screen ("Local Copy Settings…" row)
// and from the notice under the chat title. Step E (delete for companion) presents the same screen with a confirm button
// (`confirmTitle` + `completion`). View data, notice decision, formatting and edits are pure functions in TelegramCore
// (`SoftgramChatLocalCopyPanel`); see docs/contracts/step-d-chat-local-copy-panel.md.
//
// Softgram strings are plain English literals (as in SoftgramSettingsController); they are kept together here.

public enum SoftgramChatLocalCopyStrings {
    public static let title = "Local Copy"
    public static let buttonAccessibilityLabel = "Local copy settings"

    public static let recordingHeader = "Recording"
    public static let modeSwitch = "Local Copy"
    public static let modeFooter = "When on, this chat's history is downloaded in the background and new messages are added. Turning it off only stops saving: what is already saved is never deleted."

    public static let choiceHeader = "Save Before Deleting"
    public static let choiceEverything = "Everything"
    public static let choiceSizeLimit = "Size Limit"
    public static let choiceFromDate = "From"
    public static let choiceFooter = "The chat's history is saved in a local copy before the chat is deleted. Choose how much of it to keep."

    public static let limitHeader = "Limit"
    public static let limitNone = "No Limit"
    public static let limitSize = "Size Limit"
    public static let limitDate = "From Date"
    public static let limitSizeValue = "Maximum Size"
    public static let limitDateValue = "Keep From"
    public static let limitNoneFooter = "Everything this chat receives is saved according to the settings below."
    public static let limitSizeFooter = "When the copy reaches the limit, new attachments are not saved. Nothing is deleted automatically."
    public static let limitDateFooter = "Messages older than this date are not saved, text included. Already saved messages are kept."
    public static let limitPickerTitle = "Size Limit"
    public static let limitPickerCustom = "Custom…"
    public static let limitCustomTitle = "Custom Size Limit"
    public static let limitCustomMessage = "Enter the limit in GB, for example 1.5."
    public static let limitCustomPlaceholder = "GB"
    public static let cancel = "Cancel"
    public static let save = "Save"
    public static let done = "Done"

    public static let attachmentsHeader = "Save Attachments"
    public static let attachmentsFooter = "Text and message details are always saved (unless older than a date limit)."

    public static let pinnedHeader = "Pinned Messages"
    public static let pinnedTitle = "Always Save Pinned"
    public static let pinnedFooter = "Messages pinned for both sides or only for you are saved with their attachments, ignoring the type, size and date limits."

    public static let storageHeader = "Storage Used"
    public static let storageTotal = "Total"
    public static let storageText = "Text and Details"

    public static let historyHeader = "History"
    public static let historyStatus = "Status"
    public static let historySavedMessages = "Saved by History Walk"
    public static let historySavedBackTo = "Saved Back To"
    public static let historyRestart = "Restart History Download"
    public static let historyNotApplicable = "Local copy is off"
    public static let historyWaiting = "Waiting to start"
    public static let historyRunning = "Downloading history…"
    public static let historyComplete = "Complete"
    public static let historyPaused = "Paused"
    public static let historyFailed = "Stopped"

    public static let noticeLowDeviceSpace = "Not enough space on this device. History of this chat is not being saved."
    public static let noticeSizeLimitReached = "Not enough space: the local copy reached its size limit. History of this chat is not being saved."
    public static let noticeTitle = "History Is Not Being Saved"
    public static let noticeTapHint = "Tap to change the limit."

    public static func kindTitle(_ kind: SoftgramChatLocalCopyAttachmentKind) -> String {
        switch kind {
        case .photo: return "Photos"
        case .video: return "Videos"
        case .file: return "Files"
        case .voiceOrRoundVideo: return "Voice and Video Messages"
        case .audio: return "Music and Audio"
        case .stickerOrGif: return "Stickers and GIFs"
        case .other: return "Other Attachments"
        }
    }

    public static func noticeText(_ notice: SoftgramChatLocalCopyPanel.Notice) -> String {
        switch notice {
        case .lowDeviceSpace: return noticeLowDeviceSpace
        case .sizeLimitReached: return noticeSizeLimitReached
        }
    }

    public static func pauseReason(_ reason: SoftgramChatLocalCopyBackfillStatus.PauseReason?) -> String {
        switch reason {
        case .floodWait?: return "Paused: server rate limit, resumes automatically"
        case .network?: return "Paused: network problem, resumes automatically"
        case .lowSpace?: return "Paused: not enough space on this device"
        case .limitReached?: return "Paused: size limit reached"
        case nil: return historyPaused
        }
    }

    public static func backfillStatus(_ state: SoftgramChatLocalCopyPanel.BackfillState) -> String {
        switch state {
        case .notApplicable: return historyNotApplicable
        case .waiting: return historyWaiting
        case .running: return historyRunning
        case let .paused(reason, _): return pauseReason(reason)
        case .complete: return historyComplete
        case .failed: return historyFailed
        }
    }
}

private final class SoftgramChatLocalCopySettingsArguments {
    let apply: (SoftgramChatLocalCopyPanel.Edit) -> Void
    let chooseSizeLimit: () -> Void
    let toggleDatePicker: () -> Void
    let restartBackfill: () -> Void
    let confirm: () -> Void
    let selectChoice: (SoftgramChatLocalCopyPanel.DeleteChoice) -> Void

    init(apply: @escaping (SoftgramChatLocalCopyPanel.Edit) -> Void, chooseSizeLimit: @escaping () -> Void, toggleDatePicker: @escaping () -> Void, restartBackfill: @escaping () -> Void, confirm: @escaping () -> Void, selectChoice: @escaping (SoftgramChatLocalCopyPanel.DeleteChoice) -> Void) {
        self.selectChoice = selectChoice
        self.apply = apply
        self.chooseSizeLimit = chooseSizeLimit
        self.toggleDatePicker = toggleDatePicker
        self.restartBackfill = restartBackfill
        self.confirm = confirm
    }
}

private enum SoftgramChatLocalCopySettingsSection: Int32 {
    case notice
    case mode
    case limit
    case attachments
    case pinned
    case storage
    case history
    case confirm
}

private enum SoftgramChatLocalCopySettingsEntry: ItemListNodeEntry {
    case notice(String)
    case modeHeader
    case mode(Bool)
    case modeFooter
    case choiceHeader
    case choice(Int, SoftgramChatLocalCopyPanel.DeleteChoice, String, Bool)
    case choiceFooter(String)
    case limitHeader
    case limitType(Int, SoftgramChatLocalCopyPanel.LimitType, Bool)
    case limitSize(String)
    case limitDate(PresentationDateTimeFormat, Int32, Bool)
    case limitFooter(String)
    case attachmentsHeader
    case kind(Int, SoftgramChatLocalCopyAttachmentKind, Bool, String?)
    case attachmentsFooter
    case pinnedHeader
    case pinned(Bool)
    case pinnedFooter
    case storageHeader
    case storageRow(Int, String, String)
    case historyHeader
    case historyRow(Int, String, String)
    case historyRestart
    case confirm(String)
    case confirmInfo(String)

    var section: ItemListSectionId {
        switch self {
        case .notice:
            return SoftgramChatLocalCopySettingsSection.notice.rawValue
        case .modeHeader, .mode, .modeFooter, .choiceHeader, .choice, .choiceFooter:
            return SoftgramChatLocalCopySettingsSection.mode.rawValue
        case .limitHeader, .limitType, .limitSize, .limitDate, .limitFooter:
            return SoftgramChatLocalCopySettingsSection.limit.rawValue
        case .attachmentsHeader, .kind, .attachmentsFooter:
            return SoftgramChatLocalCopySettingsSection.attachments.rawValue
        case .pinnedHeader, .pinned, .pinnedFooter:
            return SoftgramChatLocalCopySettingsSection.pinned.rawValue
        case .storageHeader, .storageRow:
            return SoftgramChatLocalCopySettingsSection.storage.rawValue
        case .historyHeader, .historyRow, .historyRestart:
            return SoftgramChatLocalCopySettingsSection.history.rawValue
        case .confirm, .confirmInfo:
            return SoftgramChatLocalCopySettingsSection.confirm.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .notice: return 0
        case .modeHeader: return 100
        case .mode: return 101
        case .modeFooter: return 199
        case .choiceHeader: return 100
        case let .choice(index, _, _, _): return 101 + Int32(index)
        case .choiceFooter: return 199
        case .limitHeader: return 200
        case let .limitType(index, _, _): return 201 + Int32(index)
        case .limitSize: return 210
        case .limitDate: return 211
        case .limitFooter: return 299
        case .attachmentsHeader: return 300
        case let .kind(index, _, _, _): return 301 + Int32(index)
        case .attachmentsFooter: return 399
        case .pinnedHeader: return 400
        case .pinned: return 401
        case .pinnedFooter: return 499
        case .storageHeader: return 500
        case let .storageRow(index, _, _): return 501 + Int32(index)
        case .historyHeader: return 600
        case let .historyRow(index, _, _): return 601 + Int32(index)
        case .historyRestart: return 699
        case .confirm: return 700
        case .confirmInfo: return 701
        }
    }

    static func < (lhs: SoftgramChatLocalCopySettingsEntry, rhs: SoftgramChatLocalCopySettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    static func == (lhs: SoftgramChatLocalCopySettingsEntry, rhs: SoftgramChatLocalCopySettingsEntry) -> Bool {
        switch (lhs, rhs) {
        case let (.notice(a), .notice(b)): return a == b
        case (.modeHeader, .modeHeader), (.choiceHeader, .choiceHeader), (.modeFooter, .modeFooter), (.limitHeader, .limitHeader), (.attachmentsHeader, .attachmentsHeader), (.attachmentsFooter, .attachmentsFooter), (.pinnedHeader, .pinnedHeader), (.pinnedFooter, .pinnedFooter), (.storageHeader, .storageHeader), (.historyHeader, .historyHeader), (.historyRestart, .historyRestart):
            return true
        case let (.mode(a), .mode(b)): return a == b
        case let (.choice(a1, a2, a3, a4), .choice(b1, b2, b3, b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.choiceFooter(a), .choiceFooter(b)): return a == b
        case let (.limitType(a1, a2, a3), .limitType(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case let (.limitSize(a), .limitSize(b)): return a == b
        case let (.limitDate(a1, a2, a3), .limitDate(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case let (.limitFooter(a), .limitFooter(b)): return a == b
        case let (.kind(a1, a2, a3, a4), .kind(b1, b2, b3, b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case let (.pinned(a), .pinned(b)): return a == b
        case let (.storageRow(a1, a2, a3), .storageRow(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case let (.historyRow(a1, a2, a3), .historyRow(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case let (.confirm(a), .confirm(b)): return a == b
        case let (.confirmInfo(a), .confirmInfo(b)): return a == b
        default: return false
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! SoftgramChatLocalCopySettingsArguments
        switch self {
        case let .notice(text):
            return ItemListInfoItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.noticeTitle, text: .plain(text), style: .blocks, sectionId: self.section, closeAction: nil)
        case .modeHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.recordingHeader, sectionId: self.section)
        case let .mode(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.modeSwitch, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.apply(.mode(value ? .full : .off))
            })
        case .modeFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain(SoftgramChatLocalCopyStrings.modeFooter), sectionId: self.section)
        case .choiceHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.choiceHeader, sectionId: self.section)
        case let .choice(_, choice, title, selected):
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: title, style: .left, checked: selected, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.selectChoice(choice)
            })
        case let .choiceFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case .limitHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.limitHeader, sectionId: self.section)
        case let .limitType(_, type, selected):
            let title: String
            switch type {
            case .none: title = SoftgramChatLocalCopyStrings.limitNone
            case .size: title = SoftgramChatLocalCopyStrings.limitSize
            case .date: title = SoftgramChatLocalCopyStrings.limitDate
            }
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: title, style: .left, checked: selected, zeroSeparatorInsets: false, sectionId: self.section, action: {
                arguments.apply(.limitType(type, fallbackBytes: SoftgramChatLocalCopyPanel.defaultLimitBytes, fallbackDate: softgramChatLocalCopyDefaultLimitDate()))
            })
        case let .limitSize(value):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.limitSizeValue, label: value, sectionId: self.section, style: .blocks, action: {
                arguments.chooseSizeLimit()
            })
        case let .limitDate(dateTimeFormat, date, picking):
            return ItemListDatePickerItem(presentationData: presentationData, systemStyle: .glass, dateTimeFormat: dateTimeFormat, date: date, minDate: SoftgramChatLocalCopyPanel.datePickerMinimumTimestamp, maxDate: softgramChatLocalCopyDatePickerMaximum(), title: SoftgramChatLocalCopyStrings.limitDateValue, displayingDateSelection: picking, displayingTimeSelection: false, sectionId: self.section, style: .blocks, toggleDateSelection: {
                arguments.toggleDatePicker()
            }, toggleTimeSelection: nil, updated: { value in
                arguments.apply(.limitDate(softgramChatLocalCopyStartOfDay(value)))
            })
        case let .limitFooter(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case .attachmentsHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.attachmentsHeader, sectionId: self.section)
        case let .kind(_, kind, value, detail):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.kindTitle(kind), text: detail, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.apply(.kind(kind, value))
            })
        case .attachmentsFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain(SoftgramChatLocalCopyStrings.attachmentsFooter), sectionId: self.section)
        case .pinnedHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.pinnedHeader, sectionId: self.section)
        case let .pinned(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.pinnedTitle, value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.apply(.pinnedOverride(value))
            })
        case .pinnedFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain(SoftgramChatLocalCopyStrings.pinnedFooter), sectionId: self.section)
        case .storageHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.storageHeader, sectionId: self.section)
        case let .storageRow(_, title, value), let .historyRow(_, title, value):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: title, label: value, sectionId: self.section, style: .blocks, disclosureStyle: .none, action: nil)
        case .historyHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: SoftgramChatLocalCopyStrings.historyHeader, sectionId: self.section)
        case .historyRestart:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: SoftgramChatLocalCopyStrings.historyRestart, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.restartBackfill()
            })
        case let .confirm(title):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: title, kind: .destructive, alignment: .center, sectionId: self.section, style: .blocks, action: {
                arguments.confirm()
            })
        case let .confirmInfo(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

/// Local start of the day containing `timestamp` (the date limit is a calendar day, inclusive).
private func softgramChatLocalCopyStartOfDay(_ timestamp: Int32) -> Int32 {
    return SoftgramChatLocalCopyPanel.startOfDay(timestamp)
}

private func softgramChatLocalCopyNow() -> Int32 {
    return Int32(clamping: Int64(Date().timeIntervalSince1970))
}

/// Date offered when the user switches to a date limit without an earlier one: the start of the day 30 days ago.
private func softgramChatLocalCopyDefaultLimitDate() -> Int32 {
    return SoftgramChatLocalCopyPanel.defaultFromDate(now: softgramChatLocalCopyNow())
}

/// Latest selectable moment of the date picker: the end of today. (The picker used to get "now" as the maximum and,
/// with no minimum, "now" as the minimum too, so no day before today could be selected. A maximum of "now" would also
/// make the day-cell selection of today fall back to the previous day right after midnight.)
private func softgramChatLocalCopyDatePickerMaximum() -> Int32 {
    return Int32(clamping: Int64(softgramChatLocalCopyStartOfDay(softgramChatLocalCopyNow())) + 24 * 60 * 60 - 1)
}

private func softgramChatLocalCopySettingsEntries(viewData: SoftgramChatLocalCopyPanel.ViewData, dateTimeFormat: PresentationDateTimeFormat, strings: PresentationStrings, pickingDate: Bool, selector: (choices: [SoftgramChatLocalCopyPanel.DeleteChoice], selected: SoftgramChatLocalCopyPanel.DeleteChoice, fromDate: Int32)? = nil, confirmTitle: String?, confirmInfo: String? = nil) -> [SoftgramChatLocalCopySettingsEntry] {
    var entries: [SoftgramChatLocalCopySettingsEntry] = []
    if let notice = viewData.notice {
        entries.append(.notice(SoftgramChatLocalCopyStrings.noticeText(notice)))
    }

    let limitTypes: [SoftgramChatLocalCopyPanel.LimitType]
    if let selector {
        // Confirm context of a chat deletion: the choices decide the limit only; the copy is always ON afterwards.
        entries.append(.choiceHeader)
        for (index, choice) in selector.choices.enumerated() {
            let title: String
            switch choice {
            case .everything:
                title = SoftgramChatLocalCopyStrings.choiceEverything
            case .sizeLimit:
                title = SoftgramChatLocalCopyStrings.choiceSizeLimit
            case .fromDate:
                title = SoftgramChatLocalCopyStrings.choiceFromDate + " " + stringForMediumDate(timestamp: selector.fromDate, strings: strings, dateTimeFormat: dateTimeFormat, withTime: false)
            }
            entries.append(.choice(index, choice, title, selector.selected == choice))
        }
        entries.append(.choiceFooter(SoftgramChatLocalCopyStrings.choiceFooter))
        limitTypes = []
    } else {
        entries.append(.modeHeader)
        entries.append(.mode(viewData.mode == .full))
        entries.append(.modeFooter)
        limitTypes = SoftgramChatLocalCopyPanel.LimitType.allCases
    }

    if !limitTypes.isEmpty {
        entries.append(.limitHeader)
    }
    for (index, type) in limitTypes.enumerated() {
        entries.append(.limitType(index, type, viewData.limitType == type))
    }
    switch viewData.limitType {
    case .none:
        entries.append(.limitFooter(SoftgramChatLocalCopyStrings.limitNoneFooter))
    case .size:
        var label = SoftgramChatLocalCopyPanel.formatLimitGigabytes(viewData.limitBytes ?? 0)
        if let usage = viewData.limitUsage {
            label = "\(Int((usage * 100.0).rounded(.down)))% of \(label)"
        }
        entries.append(.limitSize(label))
        entries.append(.limitFooter(SoftgramChatLocalCopyStrings.limitSizeFooter))
    case .date:
        entries.append(.limitDate(dateTimeFormat, viewData.limitDate ?? 0, pickingDate))
        entries.append(.limitFooter(SoftgramChatLocalCopyStrings.limitDateFooter))
    }

    entries.append(.attachmentsHeader)
    for (index, row) in viewData.kinds.enumerated() {
        entries.append(.kind(index, row.kind, row.isSaved, row.storedBytes > 0 ? SoftgramChatLocalCopyPanel.formatBytes(row.storedBytes) : nil))
    }
    entries.append(.attachmentsFooter)

    entries.append(.pinnedHeader)
    entries.append(.pinned(viewData.pinnedOverride))
    entries.append(.pinnedFooter)

    entries.append(.storageHeader)
    var storageIndex = 0
    entries.append(.storageRow(storageIndex, SoftgramChatLocalCopyStrings.storageTotal, SoftgramChatLocalCopyPanel.formatBytes(viewData.totalBytes)))
    storageIndex += 1
    entries.append(.storageRow(storageIndex, SoftgramChatLocalCopyStrings.storageText, SoftgramChatLocalCopyPanel.formatBytes(viewData.textBytes)))
    storageIndex += 1
    for row in viewData.kinds where row.storedBytes > 0 {
        entries.append(.storageRow(storageIndex, SoftgramChatLocalCopyStrings.kindTitle(row.kind), SoftgramChatLocalCopyPanel.formatBytes(row.storedBytes)))
        storageIndex += 1
    }

    entries.append(.historyHeader)
    entries.append(.historyRow(0, SoftgramChatLocalCopyStrings.historyStatus, SoftgramChatLocalCopyStrings.backfillStatus(viewData.backfill)))
    if let captured = viewData.messagesCaptured {
        entries.append(.historyRow(1, SoftgramChatLocalCopyStrings.historySavedMessages, "\(captured)"))
    }
    if let oldest = viewData.oldestTimestamp {
        entries.append(.historyRow(2, SoftgramChatLocalCopyStrings.historySavedBackTo, stringForMediumDate(timestamp: oldest, strings: strings, dateTimeFormat: dateTimeFormat, withTime: false)))
    }
    if viewData.canRestartBackfill {
        entries.append(.historyRestart)
    }

    if let confirmTitle {
        entries.append(.confirm(confirmTitle))
        if let confirmInfo, !confirmInfo.isEmpty {
            entries.append(.confirmInfo(confirmInfo))
        }
    }
    return entries
}

/// The per-chat local copy settings screen ("what to keep").
///
/// - `confirmTitle == nil` (step D, chat button and notice): every edit is written at once; a Done button dismisses.
/// - `confirmTitle != nil` (step E): edits are kept as a draft; a Cancel button dismisses without writing; the confirm
///   row writes the draft policy, dismisses and calls `completion` with it. `completion` is never called on cancel.
/// - `confirmInfo` (step E, only with `confirmTitle`): maps the policy the user currently sees (the draft) to a text
///   shown under the confirm row, e.g. how much Shadow Storage will grow; nil or empty shows nothing.
///
/// - `deleteSelector` (step J, only with `confirmTitle`): the chat-level "Delete for Companion" selector replaces the
///   Local Copy switch: Everything / Size Limit / From <date>, prefilled from the chat's current limit (Everything when
///   there is no copy). Confirming turns the copy ON. There is no way to save nothing. See
///   `SoftgramChatLocalCopyPanel.DeleteChoice` and docs/contracts/step-j-chat-delete-menu-and-selector.md.
///
/// Present it with `navigationPresentation = .modal` already set (it is), e.g. `chatController.push(controller)`.
public func softgramChatLocalCopySettingsController(context: AccountContext, peerId: EnginePeer.Id, confirmTitle: String? = nil, confirmInfo: ((SoftgramChatLocalCopyPolicy) -> String?)? = nil, deleteSelector: Bool = false, completion: ((SoftgramChatLocalCopyPolicy) -> Void)? = nil) -> ViewController {
    let immediate = confirmTitle == nil
    let usesSelector = deleteSelector && !immediate
    let engine = context.engine

    // Main-queue local state: the draft overlays the stored policy so rapid edits never read a stale value.
    var storedPolicy: SoftgramChatLocalCopyPolicy?
    var draftPolicy: SoftgramChatLocalCopyPolicy?
    let draftPromise = ValuePromise<SoftgramChatLocalCopyPolicy?>(nil, ignoreRepeated: true)
    let pickingDatePromise = ValuePromise<Bool>(false, ignoreRepeated: true)
    var pickingDate = false
    // Selector state (main queue). `choice` is nil until the stored policy has arrived.
    var choice: SoftgramChatLocalCopyPanel.DeleteChoice?
    var fromDate: Int32 = softgramChatLocalCopyDefaultLimitDate()
    let choicePromise = ValuePromise<SoftgramChatLocalCopyPanel.DeleteChoice?>(nil, ignoreRepeated: true)

    var dismissImpl: (() -> Void)?
    var presentSizePickerImpl: (() -> Void)?

    let applyEdit: (SoftgramChatLocalCopyPanel.Edit) -> Void = { edit in
        guard let base = draftPolicy ?? storedPolicy else {
            return
        }
        let updated = SoftgramChatLocalCopyPanel.apply(edit, to: base)
        if case let .limitDate(date) = edit {
            fromDate = date
        }
        draftPolicy = updated
        draftPromise.set(updated)
        if immediate && updated != base {
            let _ = engine.messages.setChatLocalCopyPolicy(peerId: peerId, policy: updated).startStandalone()
        }
    }

    let arguments = SoftgramChatLocalCopySettingsArguments(
        apply: applyEdit,
        chooseSizeLimit: {
            presentSizePickerImpl?()
        },
        toggleDatePicker: {
            pickingDate = !pickingDate
            pickingDatePromise.set(pickingDate)
        },
        restartBackfill: {
            let _ = engine.messages.restartChatLocalCopyBackfill(peerId: peerId).startStandalone()
        },
        confirm: {
            guard var policy = draftPolicy ?? storedPolicy else {
                return
            }
            if usesSelector, policy.mode == .off {
                // A safety net so that a chat deletion cannot proceed without saving.
                policy.mode = .full
            }
            let _ = (engine.messages.setChatLocalCopyPolicy(peerId: peerId, policy: policy)
            |> deliverOnMainQueue).startStandalone(completed: {
                dismissImpl?()
                completion?(policy)
            })
        },
        selectChoice: { newChoice in
            guard usesSelector, let stored = storedPolicy else {
                return
            }
            let base = draftPolicy ?? stored
            let updated = SoftgramChatLocalCopyPanel.selectDeleteChoice(newChoice, draft: base, storedPolicy: stored, fromDate: fromDate, now: softgramChatLocalCopyNow())
            choice = newChoice
            if case let .fromDate(date) = updated.limit {
                fromDate = date
            }
            pickingDate = false
            pickingDatePromise.set(false)
            draftPolicy = updated
            draftPromise.set(updated)
            choicePromise.set(choice)
        }
    )

    let peerTitle = engine.data.get(TelegramEngine.EngineData.Item.Peer.RenderedPeer(id: peerId))
    |> map { renderedPeer -> String? in
        return renderedPeer?.chatMainPeer?.compactDisplayTitle
    }

    let copyData = combineLatest(
        engine.messages.chatLocalCopyState(peerId: peerId),
        engine.messages.chatLocalCopySpaceStatus(peerId: peerId),
        engine.messages.chatLocalCopyBackfillStatus(peerId: peerId)
    )

    let state = combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        copyData,
        draftPromise.get(),
        pickingDatePromise.get(),
        peerTitle,
        choicePromise.get()
    )
    |> map { presentationData, copyData, draft, pickingDate, peerTitle, _ -> (ItemListControllerState, (ItemListNodeState, SoftgramChatLocalCopySettingsArguments)) in
        let (copyState, spaceStatus, backfillStatus) = copyData
        storedPolicy = copyState.policy
        var policy = draft ?? copyState.policy
        var selectorState: (choices: [SoftgramChatLocalCopyPanel.DeleteChoice], selected: SoftgramChatLocalCopyPanel.DeleteChoice, fromDate: Int32)?
        if usesSelector {
            // First emission: preselect the default choice (and make the draft match it, so a confirm right away
            // writes it). Later: keep the user's choice while it is still offered for the stored policy.
            let validChoice = choice ?? SoftgramChatLocalCopyPanel.defaultDeleteChoice(storedPolicy: copyState.policy)
            if choice != validChoice || draft == nil {
                choice = validChoice
                if case let .fromDate(date) = copyState.policy.limit {
                    fromDate = date
                }
                policy = SoftgramChatLocalCopyPanel.selectDeleteChoice(validChoice, draft: draft ?? copyState.policy, storedPolicy: copyState.policy, fromDate: fromDate, now: softgramChatLocalCopyNow())
                draftPolicy = policy
            }
            selectorState = (SoftgramChatLocalCopyPanel.deleteChoices(), validChoice, fromDate)
        }
        // The live status is read against the policy the user sees, so a just-raised limit hides a stale notice.
        let viewData = SoftgramChatLocalCopyPanel.viewData(policy: policy, ledger: copyState.ledger, spaceStatus: spaceStatus, backfill: backfillStatus)

        let itemPresentationData = ItemListPresentationData(presentationData)
        let leftButton: ItemListNavigationButton?
        let rightButton: ItemListNavigationButton?
        if immediate {
            leftButton = nil
            // Icon buttons (as in the other glass modals) keep the title centred; wide text buttons pushed it off-centre
            // and a large Cancel pill overlapped the first row.
            rightButton = ItemListNavigationButton(content: .icon(.done), style: .bold, enabled: true, action: {
                dismissImpl?()
            })
        } else {
            leftButton = ItemListNavigationButton(content: .icon(.close), style: .regular, enabled: true, action: {
                dismissImpl?()
            })
            rightButton = nil
        }
        let title: ItemListControllerTitle
        if let peerTitle, !peerTitle.isEmpty {
            title = .textWithSubtitle(SoftgramChatLocalCopyStrings.title, peerTitle)
        } else {
            title = .text(SoftgramChatLocalCopyStrings.title)
        }
        let controllerState = ItemListControllerState(presentationData: itemPresentationData, title: title, leftNavigationButton: leftButton, rightNavigationButton: rightButton, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let entries = softgramChatLocalCopySettingsEntries(viewData: viewData, dateTimeFormat: presentationData.dateTimeFormat, strings: presentationData.strings, pickingDate: pickingDate, selector: selectorState, confirmTitle: confirmTitle, confirmInfo: confirmTitle == nil ? nil : confirmInfo?(policy))
        let listState = ItemListNodeState(presentationData: itemPresentationData, entries: entries, style: .blocks, animateChanges: true)
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: state)
    controller.navigationPresentation = .modal
    dismissImpl = { [weak controller] in
        controller?.dismiss()
    }
    presentSizePickerImpl = { [weak controller] in
        guard let controller, let presenter = controller.view.window?.rootViewController else {
            return
        }
        let sheet = UIAlertController(title: SoftgramChatLocalCopyStrings.limitPickerTitle, message: nil, preferredStyle: .actionSheet)
        for gigabytes in SoftgramChatLocalCopyPanel.limitPresetGigabytes {
            let bytes = gigabytes * SoftgramChatLocalCopyPanel.bytesPerGigabyte
            sheet.addAction(UIAlertAction(title: SoftgramChatLocalCopyPanel.formatLimitGigabytes(bytes), style: .default, handler: { _ in
                applyEdit(.limitBytes(bytes))
            }))
        }
        sheet.addAction(UIAlertAction(title: SoftgramChatLocalCopyStrings.limitPickerCustom, style: .default, handler: { _ in
            let input = UIAlertController(title: SoftgramChatLocalCopyStrings.limitCustomTitle, message: SoftgramChatLocalCopyStrings.limitCustomMessage, preferredStyle: .alert)
            input.addTextField { field in
                field.placeholder = SoftgramChatLocalCopyStrings.limitCustomPlaceholder
                field.keyboardType = .decimalPad
            }
            input.addAction(UIAlertAction(title: SoftgramChatLocalCopyStrings.cancel, style: .cancel))
            input.addAction(UIAlertAction(title: SoftgramChatLocalCopyStrings.save, style: .default, handler: { [weak input] _ in
                if let text = input?.textFields?.first?.text, let bytes = SoftgramChatLocalCopyPanel.parseLimitGigabytes(text) {
                    applyEdit(.limitBytes(bytes))
                }
            }))
            presenter.present(input, animated: true)
        }))
        sheet.addAction(UIAlertAction(title: SoftgramChatLocalCopyStrings.cancel, style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1.0, height: 1.0)
        }
        var topPresenter: UIViewController = presenter
        while let presented = topPresenter.presentedViewController {
            topPresenter = presented
        }
        topPresenter.present(sheet, animated: true)
    }
    return controller
}
