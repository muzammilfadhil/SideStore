//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let useOnDeviceAnisette = UserDefaults.standard.useOnDeviceAnisette
        if useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            do {
                return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
            } catch let error as NSError
                where (error.domain == NSURLErrorDomain || error.domain == "kCFErrorDomainCFNetwork")
                    && error.code == URLError.Code.cannotConnectToHost.rawValue {
                debugLog("[AnisetteProvider] Could not connect to the ODA host. Trying remote anisette.")
            }
        }

        debugLog("[AnisetteProvider] Fetching anisette via remote server...")
        // ODA and remote provisioning use the same Keychain slot when selected in Settings.
        let reuseProvisioning = !useOnDeviceAnisette
        do {
            return try await fetchRemote(handler: handler, reuseProvisioning: reuseProvisioning)
        } catch SideSign.AnisetteError.badServerResponse(let statusCode, _) where statusCode == 502 {
            debugLog("[AnisetteProvider] Remote anisette returned HTTP 502. Retrying once.")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return try await fetchRemote(handler: handler, reuseProvisioning: reuseProvisioning)
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler?, reuseProvisioning: Bool) async throws -> ALTAnisetteData {
        let manager = AnisetteServersManager.shared
        var serverUrlStrings = await manager.getActiveServerURLs()
        if serverUrlStrings.isEmpty {
            _ = try await manager.syncWithRemote()
            serverUrlStrings = await manager.getActiveServerURLs()
        }
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let startIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = reuseProvisioning ? AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) } : nil
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: UserDefaults.standard.disableAnisetteRotation ? [servers[startIndex]] : servers,
            startIndex: startIndex,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        if reuseProvisioning, let freshBlob = newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return anisetteData
    }
}
