//
//  EMUNNotificationServiceExtensionHandler.swift
//  Euromsg
//
//  Created by Muhammed ARAFA on 20.04.2020.
//  Copyright © 2020 Muhammed ARAFA. All rights reserved.
//

import Foundation
import UIKit

class EMUNNotificationServiceExtensionHandler {

    public static func didReceive(_ bestAttemptContent: UNMutableNotificationContent?
                                  , withContentHandler contentHandler:  @escaping (UNNotificationContent) -> Void) {

        EMPushImageLogger.startNetworkMonitor()
        Euromsg.pushTrace("NSE didReceive started. sdkVersion: \(EMKey.sdkVersion), sharedConfigured: \(Euromsg.shared != nil), diagnostics: \(Euromsg.pushDiagnosticsEnabled)")
        EMUserDefaultsUtils.markNSEStage("started")

        // Every contentHandler call goes through this wrapper so an unfinished
        // run (timeout/crash/kill) can be detected and reported on next launch.
        let contentHandler: (UNNotificationContent) -> Void = { content in
            EMUserDefaultsUtils.markNSEStage("contentHandlerCalled", completed: true)
            contentHandler(content)
        }

        guard let bestAttemptContent = bestAttemptContent else {
            Euromsg.pushError("NSE bestAttemptContent is nil, push cannot be processed at all")
            return
        }
        let userInfo = bestAttemptContent.userInfo

        if let payloadData = try? JSONSerialization.data(withJSONObject: userInfo, options: []),
           let payloadString = String(data: payloadData, encoding: .utf8) {
            Euromsg.pushTrace("NSE raw payload: \(payloadString)")
        } else {
            Euromsg.pushWarning("NSE raw payload could not be serialized for logging (non-JSON values in userInfo)")
        }

        var modifiedUserInfo = userInfo

        do {
            if let aps = modifiedUserInfo["aps"] as? [AnyHashable: Any] {
                if let alert = aps["alert"] as? String {
                    Euromsg.pushTrace("NSE aps.alert is a plain string, converting to dictionary form")
                    var newAlert = [String: String]()
                    newAlert["body"] = alert
                    var modifiedAps = aps
                    modifiedAps["alert"] = newAlert

                    modifiedUserInfo["aps"] = modifiedAps
                }
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: modifiedUserInfo, options: []) else {
            Euromsg.pushError("NSE payload JSON serialization FAILED, push shown UNPROCESSED (no image, no deliver report)")
            contentHandler(bestAttemptContent)
            return
        }

        let pushDetail: EMMessage
        do {
            pushDetail = try JSONDecoder().decode(EMMessage.self, from: data)
        } catch {
            Euromsg.pushError("NSE payload decode to EMMessage FAILED: \(error), push shown UNPROCESSED (no image, no deliver report)")
            contentHandler(bestAttemptContent)
            return
        }

        Euromsg.pushTrace("NSE payload decoded. pushId: \(pushDetail.pushId ?? "nil"), pushType: \(pushDetail.pushType ?? "nil"), mediaUrl: \(pushDetail.mediaUrl ?? "nil"), deliver: \(pushDetail.deliver ?? "nil"), category: \(pushDetail.aps?.category ?? "nil"), actionCount: \(pushDetail.actions?.count ?? 0)")
        EMUserDefaultsUtils.markNSEStage("decoded", pushId: pushDetail.pushId)

        if pushDetail.sendDeliver() {
            if let shared = Euromsg.shared {
                Euromsg.pushTrace("NSE deliver report queued for pushId: \(pushDetail.pushId ?? "nil")")
                shared.networkQueue.async {
                    Euromsg.emDeliverHandler?.reportDeliver(message: pushDetail)
                }
            } else {
                Euromsg.pushWarning("NSE deliver flag is true but Euromsg.shared is nil, deliver report SKIPPED. Is Euromsg.configure(appAlias:) called in the extension before Euromsg.didReceive?")
            }
        } else {
            Euromsg.pushTrace("NSE deliver flag is '\(pushDetail.deliver ?? "nil")', deliver report not requested")
        }

        if let notificationLoginId = EMUserDefaultsUtils.retrieveUserDefaults(userKey: EMKey.notificationLoginIdKey) as? String,
           !notificationLoginId.isEmpty {
            Euromsg.pushTrace("NSE payload saved with notificationLoginID: \(notificationLoginId)")
            EMUserDefaultsUtils.savePayloadWithId(payload: pushDetail, notificationLoginID: notificationLoginId)
        } else {
            Euromsg.pushTrace("NSE payload saved without notificationLoginID (app group defaults: \(EMUserDefaultsUtils.appGroupUserDefaults != nil ? "available" : "NOT available"))")
            EMUserDefaultsUtils.savePayload(payload: pushDetail)
        }

        // Setup carousel buttons
        if pushDetail.aps?.category == "carousel" {
            Euromsg.pushTrace("NSE carousel category detected, registering carousel actions")
            UNUNC.current().setNotificationCategories(getCarouselActionCategorySet())
        } else if pushDetail.actions?.count ?? 0 > 0 {
            Euromsg.pushTrace("NSE \(pushDetail.actions?.count ?? 0) action button(s) detected, registering category: \(pushDetail.aps?.category ?? "action_button")")
            addActionButtons(pushDetail)
        }

        // Setup notification for image/video
        let modifiedBestAttemptContent = bestAttemptContent

        if let sound = pushDetail.aps?.sound, sound.count > 0 {
            Euromsg.pushTrace("NSE custom sound set: \(sound)")
            modifiedBestAttemptContent.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: sound))
        }

        if pushDetail.pushType == "Image" || pushDetail.pushType == "Video" {
            guard let attachmentMedia = pushDetail.mediaUrl, !attachmentMedia.isEmpty else {
                Euromsg.pushError("NSE pushType is \(pushDetail.pushType ?? "") but mediaUrl is missing/empty, push shown WITHOUT image")
                contentHandler(modifiedBestAttemptContent)
                return
            }
            guard let mediaUrl = URL(string: attachmentMedia) else {
                EMPushImageLogger.report(.content, reason: "mediaUrl is not a valid URL (whitespace or non-encoded characters?)",
                                         url: attachmentMedia, pushId: pushDetail.pushId)
                contentHandler(modifiedBestAttemptContent)
                return
            }
            if mediaUrl.scheme?.lowercased() != "https" {
                Euromsg.pushWarning("NSE mediaUrl scheme is '\(mediaUrl.scheme ?? "nil")', ATS may block non-HTTPS downloads in the extension: \(attachmentMedia)")
            }
            EMUserDefaultsUtils.markNSEStage("downloadStarted", pushId: pushDetail.pushId, detail: attachmentMedia)
            loadAttachments(mediaUrl: mediaUrl, modifiedBestAttemptContent: modifiedBestAttemptContent, withContentHandler: contentHandler, pushId: pushDetail.pushId)
        } else if pushDetail.pushType == "Text" && pushDetail.actions?.count ?? 0 > 0 {
            // Intentional dummy download: gives iOS time to register the action
            // category before the notification is presented.
            Euromsg.pushTrace("NSE Text push with action buttons, performing category-registration delay download")
            let mediaUrl = URL(string: "https://google.com")!
            loadAttachments(mediaUrl: mediaUrl, modifiedBestAttemptContent: modifiedBestAttemptContent, withContentHandler: contentHandler, expectAttachment: false)
        } else if pushDetail.pushType == "Text" {
            Euromsg.pushTrace("NSE Text push, contentHandler called (no attachment expected)")
            contentHandler(modifiedBestAttemptContent)
        } else {
            Euromsg.pushError("NSE unhandled pushType: '\(pushDetail.pushType ?? "nil")' (expected exact-case Image/Video/Text), push shown WITHOUT processing")
            contentHandler(modifiedBestAttemptContent)
        }
    }

    @available(iOS 10.0, *)
    static func addActionButtons(_ detail: EMMessage) {
        let categoryIdentifier = detail.aps?.category ??  "action_button"
        if let buttons = detail.actions {
            var actionButtons: [UNNotificationAction] = []
            var index = 0
            for button in buttons {
                if #available(iOS 15.0, *) {
                    actionButtons.append(UNNotificationAction(identifier: "action_\(index)",
                                                              title: button.Title ?? "",
                                                              options: [.foreground],icon: UNNotificationActionIcon.init(systemImageName: "\(button.Icon ?? "")")))
                } else {
                    actionButtons.append(UNNotificationAction(identifier: "action_\(index)",
                                                              title: button.Title ?? "",
                                                              options: [.foreground]))
                }
                index+=1
            }
            let actionCategory = UNNotificationCategory(identifier: categoryIdentifier,
                                                        actions: actionButtons,
                                                        intentIdentifiers: [], options: [])

            UNUserNotificationCenter.current().setNotificationCategories([actionCategory])
        }
    }

    private func openLink() {
        if let url = URL(string: "") {
            UIApplication.shared.open(url)
        }
    }

    static func getCarouselActionCategorySet() -> Set<UNNotificationCategory>  {
        let categoryIdentifier = "carousel"
        let carouselNext = UNNotificationAction(identifier: "carousel.next", title: "▶", options: [])
        let carouselPrevious = UNNotificationAction(identifier: "carousel.previous", title: "◀", options: [])
        let carouselCategory = UNNotificationCategory(identifier: categoryIdentifier, actions: [carouselNext, carouselPrevious], intentIdentifiers: [], options: [])
        return [carouselCategory]
    }

    static func loadAttachments(mediaUrl: URL,
                                modifiedBestAttemptContent: UNMutableNotificationContent,
                                withContentHandler contentHandler:  @escaping (UNNotificationContent) -> Void,
                                expectAttachment: Bool = true,
                                pushId: String? = nil) {
        if expectAttachment {
            Euromsg.pushTrace("NSE attachment download starting: \(mediaUrl.absoluteString)")
        }
        let startTime = Date()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = EMPushImageLogger.downloadTimeout
        let session = URLSession(configuration: configuration)
        session.downloadTask(
            with: mediaUrl,
            completionHandler: { temporaryLocation, response, error in
                let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                let urlString = mediaUrl.absoluteString
                let report = { (category: EMPushImageLogger.Category, reason: String, details: [(String, String)]) in
                    EMPushImageLogger.report(category, reason: reason, url: urlString, pushId: pushId,
                                             details: details + [("elapsedMs", "\(elapsedMs)")])
                }
                if let err = error {
                    if expectAttachment {
                        report(EMPushImageLogger.category(for: err), "download failed", EMPushImageLogger.errorDetails(err))
                    }
                    contentHandler(modifiedBestAttemptContent)
                    return
                }

                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                let mimeType = response?.mimeType ?? ""
                var fileSize: Int64 = -1
                if let path = temporaryLocation?.path,
                   let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                   let size = attributes[.size] as? Int64 {
                    fileSize = size
                }
                if expectAttachment {
                    Euromsg.pushTrace("NSE download finished in \(elapsedMs)ms. httpStatus: \(statusCode), contentType: \(mimeType.isEmpty ? "nil" : mimeType), fileSize: \(fileSize) bytes")
                }

                guard expectAttachment else {
                    contentHandler(modifiedBestAttemptContent)
                    return
                }

                let responseDetails: [(String, String)] = [("httpStatus", "\(statusCode)"),
                                                           ("contentType", mimeType.isEmpty ? "nil" : mimeType),
                                                           ("bytes", "\(fileSize)")]
                if statusCode >= 400 {
                    report(EMPushImageLogger.category(forHTTPStatus: statusCode), "download returned HTTP \(statusCode)", responseDetails)
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
                guard !mimeType.isEmpty else {
                    report(.content, "response has no content-type, file type cannot be determined", responseDetails)
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
                let fileType = self.determineType(fileType: mimeType)
                if fileType == ".tmp" {
                    report(.content, "unsupported content-type (supported: image/jpeg, image/png, image/gif, video/mp4)", responseDetails)
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
                if fileSize > 10 * 1024 * 1024 {
                    Euromsg.pushWarning("NSE downloaded file is \(fileSize) bytes, iOS attachment size limit (10MB for images) may reject it, URL: \(urlString)")
                }
                guard let temporaryLocation = temporaryLocation else {
                    report(.sdkDevice, "download reported success but temporary file is missing", responseDetails)
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
                let fileName = temporaryLocation.lastPathComponent.appending(fileType)
                let temporaryDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent(fileName)
                do {
                    try FileManager.default.moveItem(at: temporaryLocation,
                                                     to: temporaryDirectory)
                } catch {
                    report(.sdkDevice, "downloaded file could not be moved", responseDetails + EMPushImageLogger.errorDetails(error))
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
                do {
                    let attachment = try UNNotificationAttachment(identifier: "",
                                                                  url: temporaryDirectory, options: nil)
                    modifiedBestAttemptContent.attachments = [attachment]
                    Euromsg.pushTrace("NSE attachment created successfully (\(fileType), \(fileSize) bytes), contentHandler called WITH image")
                    contentHandler(modifiedBestAttemptContent)
                    if FileManager.default.fileExists(atPath: temporaryDirectory.path) {
                        try? FileManager.default.removeItem(at: temporaryDirectory)
                    }
                } catch {
                    report(EMPushImageLogger.category(forAttachmentError: error), "attachment could not be created",
                           responseDetails + EMPushImageLogger.errorDetails(error))
                    contentHandler(modifiedBestAttemptContent)
                    return
                }
        }).resume()
    }

    static func determineType(fileType: String) -> String {
        switch fileType {
        case "video/mp4":
            return ".mp4"
        case "image/jpeg":
            return ".jpg"
        case "image/gif":
            return ".gif"
        case "image/png":
            return ".png"
        default:
            return ".tmp"
        }
    }

}
