import CoreImage
import SwiftUI
#if canImport(UIKit)
  import UIKit
  private typealias PlatformImage = UIImage
#elseif canImport(AppKit)
  import AppKit
  private typealias PlatformImage = NSImage
#endif

/// Invite-code device enrollment: host shows a QR carrying the wrapped
/// file key (ciphertext only — the shim relays it but cannot read it),
/// and a joining device scans/enters the code to import the wrapped key.
public struct DeviceEnrollmentView: View {
  var fileID: String

  @State private var invite: E2EKeyManager.InviteCode?
  @State private var qrImage: PlatformImage?
  @State private var inviteCodeString: String?
  @State private var error: String?
  @State private var joinCode = ""
  @State private var joinMessage: String?
  @State private var joinBlockedCode: String?

  public init(fileID: String) { self.fileID = fileID }

  public var body: some View {
    Form {
      Section {
        Text("Share Dollar Den with another device without ever showing it your money. The code carries only an encrypted key.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Host a new device") {
        Button("Generate invite code") {
          do {
            let fresh = try E2EKeyManager.makeInvite(fileID: fileID)
            let payload = try JSONEncoder().encode(fresh)
            invite = fresh
            qrImage = renderQRImage(data: payload)
            inviteCodeString = payload.base64EncodedString()
            error = nil
          } catch {
            self.error = "Could not generate an invite on this device."
          }
        }
        if invite != nil {
          // Re-rendered on a 15s tick so the 10-min TTL is enforced in UI:
          // once expired the QR is replaced by an "expired" notice.
          TimelineView(.periodic(from: Date(), by: 15)) { _ in
            if let invite, !invite.isExpired {
              qrSection(for: invite)
            } else {
              Text("Invite expired — generate a new code.")
                .font(.footnote)
                .foregroundStyle(.red)
            }
          }
        }
      }
      Section("Join with a code") {
        TextField("Paste invite code", text: $joinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
          .onChange(of: joinCode) { _, _ in
            // Clear on ANY edit so stale invalid/expired/skeleton messages
            // disappear while typing (and a blocked code unblocks for retry).
            joinBlockedCode = nil
            joinMessage = nil
          }
        Button("Join") {
          join()
        }
        .disabled(
          joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (joinBlockedCode != nil && joinCode == joinBlockedCode))
        if let joinMessage {
          Text(joinMessage)
            .font(.footnote)
            .foregroundStyle(.secondary)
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
  private func qrSection(for invite: E2EKeyManager.InviteCode) -> some View {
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
    Text("Invite expires \(invite.expiresAt, style: .relative) — scan it soon.")
      .font(.footnote)
      .foregroundStyle(.secondary)
    if let inviteCodeString {
      Text(inviteCodeString)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        #if os(iOS)
          .textSelection(.enabled)
        #endif
        .accessibilityLabel("Invite code text")
    }
  }

  private func join() {
    let trimmed = joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    guard let code = decodeInvite(trimmed) else {
      joinBlockedCode = nil
      joinMessage = "That code doesn't look like a Dollar Den invite. Paste the full code and try again."
      return
    }
    if code.isExpired {
      joinBlockedCode = nil
      joinMessage = "That code expired — ask the host for a new one."
      return
    }
    // Decoded and unexpired, but importing still needs the ephemeral X25519
    // exchange bound to this device's public key — so stop here, honestly.
    joinBlockedCode = joinCode
    joinMessage =
      "Code checks out, but device joining lands with the X25519 exchange (skeleton) — no key was imported."
  }

  private func decodeInvite(_ text: String) -> E2EKeyManager.InviteCode? {
    if let raw = text.data(using: .utf8),
      let code = try? JSONDecoder().decode(E2EKeyManager.InviteCode.self, from: raw)
    {
      return code
    }
    if let data = Data(base64Encoded: text),
      let code = try? JSONDecoder().decode(E2EKeyManager.InviteCode.self, from: data)
    {
      return code
    }
    return nil
  }

  /// Rendered ONCE per Generate tap; the body only reads the stored image.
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
