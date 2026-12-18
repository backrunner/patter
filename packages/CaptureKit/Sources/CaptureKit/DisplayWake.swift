import Foundation
import IOKit.pwr_mgt

/// Players and browsers keep the display awake exactly while a video is on screen.
/// macOS publishes those claims, so a film can be told from a podcast without looking at either.
public enum DisplayWake {
    /// Bundle identifiers of the apps that keep the display awake now.
    public static func applications() -> Set<String> {
        var table: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&table) == kIOReturnSuccess,
              let claims = table?.takeRetainedValue() as? [Int: [[String: Any]]] else { return [] }
        return Set(processes(in: claims).compactMap(AudioSourceCatalog.owningBundleIdentifier))
    }

    static func processes(in table: [Int: [[String: Any]]]) -> Set<pid_t> {
        // Chromium still files its claim under the name macOS used before 10.8.
        let types = [kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep]
        return Set(table.flatMap { holder, claims in
            claims.filter { claim in
                (claim[kIOPMAssertionLevelKey] as? Int ?? 0) != 0
                    && types.contains(claim[kIOPMAssertionTypeKey] as? String ?? "")
            }
            // A system service can hold the claim for the app that asked.
            .compactMap { pid_t(exactly: $0["AssertionOnBehalfOfPID"] as? Int ?? holder) }
        })
    }
}
