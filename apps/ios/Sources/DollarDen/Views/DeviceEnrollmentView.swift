import CoreImage
import CryptoKit
import Foundation
import SwiftUI
#if canImport(UIKit)
  import UIKit
  private typealias PlatformImage = UIImage
#elseif canImport(AppKit)
  import AppKit
  private typealias PlatformImage = NSImage
#endif

/// Invite-code device enrollment: the host shows a kc3 compact invite
/// (`kc3.` + base64url payload carrying the household id + secret, no
/// expiry) as a QR + copyable text, and a joining device pastes the code to
/// adopt the household.
///
/// keep-cooking style: the QR is the only "login". The host code is
/// tap-to-show ONLY (never auto-generated on appear); the joiner pastes a
/// code, and joining a *different* household requires an explicit second-tap
/// gate because the switch erases this device's local budget data.
public struct DeviceEnrollmentView: View {
  /// Posted when a join succeeds; `userInfo["householdID"]` carries the new
  /// household ID so the app root rebuilds stores for it. (SettingsView
  /// has no ownership of stores, so a notification — not a binding — drives
  /// the swap. `onJoin` closures are also supported for previews/tests.)
  public static let didJoinNotification = Notification.Name("den.dollar.deviceDidJoin")

  /// Legacy file identifier (pre-kc3 hosts wrapped a per-file key). Kept so
  /// existing call sites are unchanged; the kc3 host flow derives
  /// everything from `HouseholdIdentity` and ignores it.
  var fileID: String
  var onJoin: ((String) -> Void)?

  @State private var inviteText: String?
  @State private var qrImage: PlatformImage?
  @State private var error: String?
  @State private var joinCode = ""
  @State private var joinMessage: String?
  @State private var joinSucceeded = false
  /// First-tap kc3 text for a *different* household: the Join button flips
  /// to the explicit erase-and-switch gate until the code is edited (which
  /// clears it) or tapped a second time (which proceeds).
  @State private var pendingSwitchCode: String?

  public init(fileID: String) { self.fileID = fileID; self.onJoin = nil }
  public init(fileID: String, onJoin: ((String) -> Void)?) {
    self.fileID = fileID
    self.onJoin = onJoin
  }

  public var body: some View {
    Form {
      Section {
        Text("Share Dollar Den with another device without ever showing it your money. The code carries only the household secret — never your budget.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Host a new device") {
        Button("Show invite code") {
          generateInvite()
        }
        if let text = inviteText {
          qrSection(text: text)
        }
      }
      Section("Join with a code") {
        TextField("Paste invite code", text: $joinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
          .onChange(of: joinCode) { _, _ in
            // Clear on ANY edit so stale messages disappear while typing
            // and an armed household-switch gate disarms for retry.
            pendingSwitchCode = nil
            joinSucceeded = false
            joinMessage = nil
          }
        Button {
          join()
        } label: {
          Text(
            pendingSwitchCode != nil
              ? "Join anyway — erase this device's data" : "Join")
        }
        .disabled(joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if let joinMessage {
          Text(joinMessage)
            .font(.footnote)
            .foregroundStyle(joinSucceeded ? .green : .secondary)
        }
      }
      if let error {
        Section {
          Label(error, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.red)
        }
      }
    }
    .navigationTitle("Devices")
  }

  @ViewBuilder
  private func qrSection(text bundle: String) -> some View {
    #if canImport(UIKit)
      if let qrImage {
        Image(uiImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 240)
          .frame(maxWidth: .infinity, alignment: .center)
          .accessibilityLabel("Device invite QR code")
      }
    #elseif canImport(AppKit)
      if let qrImage {
        Image(nsImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 240)
          .frame(maxWidth: .infinity, alignment: .center)
          .accessibilityLabel("Device invite QR code")
      }
    #endif
    Text("Scan with your other device to join this household. The code never expires — hide it when done.")
      .font(.footnote)
      .foregroundStyle(.secondary)
    Text(bundle)
      .font(.caption.monospaced())
      .foregroundStyle(.secondary)
      #if os(iOS)
        .textSelection(.enabled)
      #endif
      .accessibilityLabel("Invite code text")
  }

  private func join() {
    guard !joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let candidate = joinCode
    do {
      let parsed = try E2EKeyManager.parseCompact(candidate)
      let current = HouseholdIdentity.storedHouseholdId ?? ""
      if !current.isEmpty, parsed.householdId != current, pendingSwitchCode != candidate {
        // First tap for a different household: arm the explicit gate and
        // stop before touching anything destructive.
        pendingSwitchCode = candidate
        joinSucceeded = false
        joinMessage =
          "This code is for a different household. Joining erases this device's local budget data."
        return
      }
      let oldID = HouseholdIdentity.storedHouseholdId
      let newID = try HouseholdIdentity.acceptInvite(candidate)
      if let old = oldID, old != newID {
        wipeLocalData(forHousehold: old)
      }
      UserDefaults.standard.set(newID, forKey: "den.dollar.householdID")
      NotificationCenter.default.post(
        name: Self.didJoinNotification,
        object: nil,
        userInfo: ["householdID": newID])
      onJoin?(newID)
      pendingSwitchCode = nil
      joinSucceeded = true
      joinMessage =
        "Device joined! This device now shares the household budget. If the budget looks empty, pull to refresh or tap Sync now — then restart the app."
    } catch {
      pendingSwitchCode = nil
      joinSucceeded = false
      let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix(E2EKeyManager.compactPrefix) {
        joinMessage = "Code does not match — it was mistyped or tampered with."
      } else {
        joinMessage = "That text is not a Dollar Den invite."
      }
    }
  }

  /// Erase the OLD household's local data after a household switch: delete
  /// its budget/outbox files and reset its sync cursor keys so the next sync
  /// for that household starts clean. The new household's stores are rebuilt
  /// by the app root on `didJoinNotification`.
  private func wipeLocalData(forHousehold oldID: String) {
    let directory = Self.directory(forOldHousehold: oldID)
    if let files = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    {
      for url in files
      where url.lastPathComponent.hasPrefix("budget-")
        || url.lastPathComponent.hasPrefix("outbox.json")
      {
        try? FileManager.default.removeItem(at: url)
      }
    }
    UserDefaults.standard.removeObject(forKey: SyncEngine.sinceKey(for: oldID))
    UserDefaults.standard.removeObject(forKey: SyncEngine.merkleKey(for: oldID))
  }

  /// Account-scoped container for a household being left behind. Mirrors
  /// `DollarDenApp.directory(for:)` (which lives in the app target and is
  /// not visible here): `<sanitized-prefix>-<hash8>` where `hash8` is the
  /// first 8 hex chars of SHA256(accountID).
  private static func directory(forOldHousehold raw: String) -> URL {
    let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.@"))
    let sanitized = raw.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
    let stem = sanitized.isEmpty ? "acct" : String(sanitized.prefix(32))
    let digest = SHA256.hash(data: Data(raw.utf8))
    let hash8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return base.appendingPathComponent("\(stem)-\(hash8)", isDirectory: true)
  }

  /// Build the kc3 compact export for the host (householdId + 32-byte
  /// syncCode, `nil` hint for the built-in server) and render both the text
  /// and the `CIQRCodeGenerator` image from the kc3 string bytes. kc3 codes
  /// never expire, so there is no TTL tick and no fallback envelope.
  private func generateInvite() {
    do {
      let householdId = try HouseholdIdentity.ensureIdentity()
      UserDefaults.standard.set(householdId, forKey: "den.dollar.householdID")
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      // Seed the file key from the household secret when absent so
      // seal/open works immediately on the host.
      if (try? E2EKeyManager.loadFileKey(fileID: householdId)) == nil {
        try? E2EKeyManager.storeRawKey(syncCode, fileID: householdId)
      }
      let code = E2EKeyManager.exportCompact(
        householdId: householdId, syncCode: syncCode, hint: nil)
      guard !code.isEmpty, let payload = code.data(using: .utf8) else {
        throw E2EKeyManager.KeyError.generationFailed
      }
      inviteText = code
      qrImage = renderQRImage(data: payload)
      self.error = nil
    } catch {
      self.error = "Could not generate an invite on this device."
    }
  }

  /// Rendered ONCE per Show tap; the body only reads the stored image.
  private func renderQRImage(data payload: Data) -> PlatformImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(payload, forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    let context = CIContext()
    guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    #if canImport(UIKit)
      return UIImage(cgImage: cg)
    #elseif canImport(AppKit)
      return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    #else
      return nil
    #endif
  }
}
