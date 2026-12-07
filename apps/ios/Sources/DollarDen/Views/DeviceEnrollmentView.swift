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
  /// Optional server invite code (from the host's "Show server code"):
  /// required when the household already has an enrolled device.
  @State private var serverJoinCode = ""
  @State private var joinMessage: String?
  @State private var joinSucceeded = false
  /// Minted single-use server code shown by the host (NOT the kc3 file-key
  /// invite above — this one authorizes server enrollment only).
  @State private var serverCode: String?
  @State private var serverExpiry: String?
  @State private var serverBusy = false
  @State private var serverError: String?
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
        Text("Link another one of your devices. The code holds the key to your budget — anyone who scans it can read everything. Only share it with a device you own.")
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
        Button("Show server code") {
          Task { await generateServerCode() }
        }
        .disabled(serverBusy)
        if serverBusy {
          ProgressView()
        }
        if let code = serverCode {
          Text(code)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            #if os(iOS)
              .textSelection(.enabled)
            #endif
            .accessibilityLabel("Server invite code text")
          Text(
            "Single use — expires \(serverExpiry ?? "in 24 hours"). Read it to the joining device; it types it below alongside the invite code."
          )
          .font(.footnote)
          .foregroundStyle(.secondary)
        }
        if let serverError {
          Text(serverError)
            .font(.footnote)
            .foregroundStyle(.red)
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
        TextField("Server code from host (if asked)", text: $serverJoinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
          .onChange(of: serverJoinCode) { _, _ in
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

  /// Short fingerprints for the out-of-band compare: `kid` + first 8 hex of
  /// the household hash, for both the parsed invite and this device.
  private func fingerprints(
    inviteHouseholdId: String, inviteCode: Data
  ) -> (invite: String, local: String) {
    let inviteKid = HouseholdIdentity.kid(for: inviteCode)
    let inviteHash8 = String(
      HouseholdIdentity.householdHash(syncCode: inviteCode, householdId: inviteHouseholdId)
        .prefix(8))
    let invite = "\(inviteKid) · \(inviteHash8)"
    var local = "none"
    if let current = HouseholdIdentity.storedHouseholdId, !current.isEmpty,
      let code = try? HouseholdIdentity.loadSyncCode(householdId: current)
    {
      let kid = HouseholdIdentity.kid(for: code)
      let hash8 = String(
        HouseholdIdentity.householdHash(syncCode: code, householdId: current).prefix(8))
      local = "\(kid) · \(hash8)"
    }
    return (invite, local)
  }

  private func join() {
    guard !joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let candidate = joinCode
    let parsed: (householdId: String, syncCode: Data, hint: String?)
    do {
      parsed = try E2EKeyManager.parseCompact(candidate)
    } catch {
      // Parse failure: the text is not an invite at all, or it looks like
      // one but fails verification (mistyped/tampered).
      pendingSwitchCode = nil
      joinSucceeded = false
      let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.hasPrefix(E2EKeyManager.compactPrefix) {
        joinMessage = "Code does not match — it was mistyped or tampered with."
      } else {
        joinMessage = "That text is not a Dollar Den invite."
      }
      return
    }
    let current = HouseholdIdentity.storedHouseholdId ?? ""
    if !current.isEmpty, parsed.householdId != current, pendingSwitchCode != candidate {
      // First tap for a different household: arm the explicit gate and
      // stop before touching anything destructive. Show fingerprints so
      // the user can compare out-of-band before the erase-and-switch tap.
      let (invite, local) = fingerprints(
        inviteHouseholdId: parsed.householdId, inviteCode: parsed.syncCode)
      pendingSwitchCode = candidate
      joinSucceeded = false
      joinMessage =
        "This code is for a different household. Compare out-of-band — invite \(invite) vs this device \(local) — then tap Join again to erase this device's local budget data and switch."
      return
    }
    // joinNow never throws: the parse/gate above return early, and server +
    // Keychain failures are reported through joinMessage inside the Task.
    let oldID = HouseholdIdentity.storedHouseholdId
    joinNow(parsed: parsed, candidate: candidate, oldID: oldID)
  }

  /// Server enrollment first, local adoption second: the enroll needs only
  /// the parsed hash (no local state), so a bad server code fails BEFORE
  /// anything local is touched. Enrolling first also covers the household
  /// switch — the binding rebounds to the new household on success.
  @MainActor
  private func joinNow(
    parsed: (householdId: String, syncCode: Data, hint: String?),
    candidate: String, oldID: String?
  ) {
    Task {
      let hash = HouseholdIdentity.householdHash(
        syncCode: parsed.syncCode, householdId: parsed.householdId)
      let trimmed = serverJoinCode.trimmingCharacters(in: .whitespacesAndNewlines)
      do {
        try await DeviceAuth.enrollIfNeeded(
          baseURL: Config.shimBaseURL, householdHash: hash,
          inviteCode: trimmed.isEmpty ? nil : trimmed)
      } catch let authError as DeviceAuth.AuthError where authError == .http(403) {
        // Occupied household and the code is missing/invalid/used: nothing
        // local changed — the host mints a fresh one (single-use, 24h). The
        // armed household-switch gate stays armed (only editing the code
        // disarms it), so the user taps Join again right after pasting the
        // fresh server code instead of re-arming the gate.
        joinSucceeded = false
        joinMessage =
          "The server needs a fresh code from the host: Devices → Show server code (each code works once, then ask for a new one)."
        return
      } catch {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Could not reach the server — check the connection and try again."
        return
      }
      do {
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
        // A successful switch invalidates any displayed host invite.
        inviteText = nil
        qrImage = nil
        error = nil
        joinMessage =
          "Device joined! This device now shares the household budget. If the budget looks empty, pull to refresh or tap Sync now — then restart the app."
      } catch let keyError as E2EKeyManager.KeyError where keyError == .invalidInvite {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Code does not match — it was mistyped or tampered with."
      } catch {
        pendingSwitchCode = nil
        joinSucceeded = false
        joinMessage = "Could not save the new household on this device. Try again."
      }
    }
  }

  /// Erase the OLD household's local data after a household switch: delete
  /// its budget/outbox/deferred files (including `outbox.json.corrupt-*`
  /// move-aside backups, matched by `outbox.json` prefix), its Keychain
  /// secret + file key, and its v1 + v2 cursor/applied UserDefaults keys so
  /// the next sync for that household starts clean. The new household's
  /// stores are rebuilt
  /// by the app root on `didJoinNotification`.
  private func wipeLocalData(forHousehold oldID: String) {
    // Derive the old v2 hash BEFORE deleting Keychain material.
    var oldHash: String?
    if let secret = try? HouseholdIdentity.loadSyncCode(householdId: oldID) {
      oldHash = HouseholdIdentity.householdHash(syncCode: secret, householdId: oldID)
    }
    let directory = HouseholdPaths.directory(for: oldID)
    if let files = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    {
      for url in files
      where url.lastPathComponent.hasPrefix("budget-")
        || url.lastPathComponent.hasPrefix("outbox.json")
        || url.lastPathComponent.hasPrefix("deferred-")
      {
        try? FileManager.default.removeItem(at: url)
      }
    }
    // Keychain: old household secret + file key.
    E2EKeyManager.deleteFileKey(fileID: HouseholdIdentity.accountName(for: oldID))
    E2EKeyManager.deleteFileKey(fileID: oldID)
    // V1 cursors.
    UserDefaults.standard.removeObject(forKey: SyncEngine.sinceKey(for: oldID))
    UserDefaults.standard.removeObject(forKey: SyncEngine.merkleKey(for: oldID))
    // V2 cursors/applied: per-hash keys — removable only when the hash was
    // derivable before the Keychain delete. Otherwise they remain on disk
    // (per-hash namespaced, never read again for this household).
    if let oldHash {
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2SinceKey(for: oldHash))
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2SeqKey(for: oldHash))
      UserDefaults.standard.removeObject(forKey: SyncEngine.v2AppliedKey(for: oldHash))
    }
  }

  /// Mint a single-use server invite for a joining device: enroll first
  /// (binds this host if it enrolled before the binding migration), then
  /// mint. The code authorizes *server enrollment* only — the file key still
  /// travels via the kc3 invite above. Failures surface as text; a stale code
  /// is never left on screen.
  @MainActor
  private func generateServerCode() async {
    serverBusy = true
    serverError = nil
    serverCode = nil
    serverExpiry = nil
    defer { serverBusy = false }
    do {
      let householdId = try HouseholdIdentity.ensureIdentity()
      let syncCode = try HouseholdIdentity.loadSyncCode(householdId: householdId)
      let hash = HouseholdIdentity.householdHash(
        syncCode: syncCode, householdId: householdId)
      try await DeviceAuth.enrollIfNeeded(baseURL: Config.shimBaseURL, householdHash: hash)
      let invite = try await DeviceAuth.mintInviteCode(
        baseURL: Config.shimBaseURL, householdHash: hash)
      serverCode = invite.code
      serverExpiry = invite.expiresAt
    } catch let authError as DeviceAuth.AuthError where authError == .http(403) {
      serverError =
        "This device is not enrolled for the household — join it with a server code first."
    } catch {
      serverError = "Could not mint a server code — check the connection and try again."
    }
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
      // Align the file key FROM the syncCode (overwrite): the host seals
      // with the file key, so it must equal the secret the invite carries.
      // A Keychain failure propagates — no unusable invite is shown.
      try E2EKeyManager.storeRawKey(syncCode, fileID: householdId)
      let code = E2EKeyManager.exportCompact(
        householdId: householdId, syncCode: syncCode, hint: nil)
      guard !code.isEmpty, let payload = code.data(using: .utf8) else {
        throw E2EKeyManager.KeyError.generationFailed
      }
      inviteText = code
      qrImage = renderQRImage(data: payload)
      self.error = nil
    } catch {
      // Never leave a stale invite visible after a failure.
      inviteText = nil
      qrImage = nil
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
