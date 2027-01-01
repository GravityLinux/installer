// SPDX-License-Identifier: GPL-2.0-only
import Foundation

// This qualified universal recovery also has a J700 restore identity.
enum QualifiedRestore {
    static let v26_6_2 = RestoreProfile(
        version: "26.6.2",
        url: URL(string: "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/A2A24B94-1FC1-45A3-93F7-C51B02AF1F4D/UniversalMac_26.6.2_25G83_Restore.ipsw")!,
        member: "022-22048-093.dmg.aea",
        decodedSHA256: "eeda386b1fb66a313cadef26e3e7ee06643d4d5ea8b3330a411a118ac7d14ed3",
        encoding: .aea(
            encryptedSHA256: "4e91f4949f0614de01f44434bce2a5a45b0e0a92ca0e3b06cd55c229752a9754",
            // Apple-published release material; original qualification provenance:
            // https://wkms-public.apple.com/fcs-keys/iH707G4WnpWgYOxDeMRHQUtlbIsfVaeIA86lDBYsT2U=
            key: "base64:WYNVRNc/IXaQQi1cN2hGFNsELwlDuMHjSRi97lyIQJo="),
        restoreBundleFallback: "restore")

    // Qualified against Apple's released macOS 27.3 (26C62) universal restore
    // IPSW; its BuildManifest includes j813ap/j815ap (t8142) and j873sap (t6050).
    static let v27_3 = RestoreProfile(
        version: "27.3",
        url: URL(string: "https://updates.cdn-apple.com/2026FallFCS/4686dae0-e307-41d0-91de-505318423d84/UniversalMac_27.3_26C62_Restore.ipsw")!,
        member: "022-22616-088.dmg.aea",
        decodedSHA256: "47c39cd60972f448a4f21ba8e2ad3a29d59a7cc8b829eec7d3285739c383a3da",
        encoding: .aea(
            encryptedSHA256: "5f9f49e7d596b279efa3ec3ad3b346e67a57eb12dcea03342a456408a86a6541",
            // Apple-published release material; original qualification provenance:
            // https://wkms-public.apple.com/fcs-keys/is1saMvXtMUhmnk7-aDJm_BUOM_VkdWos5xxBewT4BA=
            key: "base64:UF9Sqni7J8q2V2goSgD/Tz0hkGcRpowXXkXykgdeJNE="),
        restoreBundleFallback: "restore")
}
