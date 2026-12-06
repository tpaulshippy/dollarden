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
  @State private var error: String?
  @State private var joinCode = ""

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
            invite = try E2EKeyManager.makeInvite(fileID: fileID)
            error = nil
          } catch {
            self.error = "Could not generate an invite on this device."
          }
        }
        if let invite {
          #if canImport(UIKit)
            if let qr = qrImage(for: invite) {
              Image(uiImage: qr)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 240)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityLabel("Device invite QR code")
            }
          #elseif canImport(AppKit)
            if let qr = qrImage(for: invite) {
              Image(nsImage: qr)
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
        }
      }
      Section("Join with a code") {
        TextField("Paste invite code", text: $joinCode)
          .neverAutocapitalize()
          .autocorrectionDisabled()
        Button("Join") {
          // Skeleton: decode + import the wrapped key via E2EKeyManager.
          // Full X25519-bound exchange is Phase-2 hardening work.
        }
        .disabled(joinCode.isEmpty)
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

  private func qrImage(for invite: E2EKeyManager.InviteCode) -> PlatformImage? {
    guard let payload = try? JSONEncoder().encode(invite) else { return nil }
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
