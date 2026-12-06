import CoreImage
import CoreImage.CIFilterBuiltIn
import SwiftUI
import UIKit

/// Invite-code device enrollment (keep-cooking pattern, plan.md §7).
///
/// Host device: shows a QR code carrying the wrapped file key (ciphertext
/// only — the shim relays it but cannot read it).
/// Joining device: scans/enters the code to import the wrapped key.
public struct DeviceEnrollmentView: View {
  var fileID: String

  @State private var invite: E2EKeyManager.InviteCode?
  @State private var error: String?
  @State private var joinCode = ""

  public init(fileID: String) { self.fileID = fileID }

  public var body: some View {
    Form {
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
          if let qr = qrImage(for: invite) {
            Image(uiImage: qr)
              .interpolation(.none)
              .resizable()
              .scaledToFit()
              .frame(maxWidth: 240)
              .accessibilityLabel("Device invite QR code")
          }
          Text("Expires \(invite.expiresAt, style: .relative)")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section("Join with a code") {
        TextField("Paste invite code", text: $joinCode)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        Button("Join") {
          // Skeleton: decode + import the wrapped key via E2EKeyManager.
          // Full X25519-bound exchange is Phase-2 hardening work.
        }
        .disabled(joinCode.isEmpty)
      }
      if let error {
        Section { Text(error).foregroundStyle(.red) }
      }
    }
    .navigationTitle("Devices")
  }

  private func qrImage(for invite: E2EKeyManager.InviteCode) -> UIImage? {
    guard let payload = try? JSONEncoder().encode(invite) else { return nil }
    let filter = CIFilter.qrCodeGenerator()
    filter.message = payload
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    let context = CIContext()
    guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cg)
  }
}
