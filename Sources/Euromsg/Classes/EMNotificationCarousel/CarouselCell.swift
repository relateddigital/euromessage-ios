//
//  CarouselCell.swift
//  NotificationContent
//
//  Created by Muhammed ARAFA on 11.05.2020.
//  Copyright © 2020 Muhammed ARAFA. All rights reserved.
//

import UIKit

class CarouselCell: UICollectionViewCell {

    @IBOutlet weak var imageView: UIImageView!
    @IBOutlet weak var title: UILabel!
    @IBOutlet weak var content: UILabel!

    // Cells are reused while paging, so each failing URL is reported once per process.
    // Accessed only on the main thread.
    private static var reportedFailedUrls = Set<String>()

    func setupCell(imageUrl: String?, title: String?, content: String?) {
        self.title.text = title
        self.content.text = content
        guard let imageUrl = imageUrl, !imageUrl.isEmpty else { return }
        guard let url = URL(string: imageUrl) else {
            CarouselCell.reportImageFailure(.content, "carousel image URL is not a valid URL", imageUrl: imageUrl)
            return
        }
        let startTime = Date()
        let task = URLSession.shared.dataTask(with: url, completionHandler: { (data, response, error) in
            let elapsed = ("elapsedMs", "\(Int(Date().timeIntervalSince(startTime) * 1000))")
            if let error = error {
                CarouselCell.reportImageFailure(EMPushImageLogger.category(for: error), "carousel image download failed",
                                                imageUrl: imageUrl, details: EMPushImageLogger.errorDetails(error) + [elapsed])
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let responseDetails = [("httpStatus", "\(statusCode)"),
                                   ("contentType", response?.mimeType ?? "nil"),
                                   ("bytes", "\(data?.count ?? -1)"),
                                   elapsed]
            if statusCode >= 400 {
                CarouselCell.reportImageFailure(EMPushImageLogger.category(forHTTPStatus: statusCode),
                                                "carousel image download returned HTTP \(statusCode)",
                                                imageUrl: imageUrl, details: responseDetails)
                return
            }
            guard let unwrappedData = data, let image = UIImage(data: unwrappedData) else {
                CarouselCell.reportImageFailure(.content, "carousel image data could not be decoded",
                                                imageUrl: imageUrl, details: responseDetails)
                return
            }
            DispatchQueue.main.async {
                self.imageView.image = image
            }
        })
        task.resume()
    }

    private static func reportImageFailure(_ category: EMPushImageLogger.Category, _ reason: String,
                                           imageUrl: String, details: [(String, String)] = []) {
        DispatchQueue.main.async {
            guard reportedFailedUrls.insert(imageUrl).inserted else { return }
            EMPushImageLogger.report(category, reason: reason, url: imageUrl, pushId: nil,
                                     details: [("source", "carousel")] + details)
        }
    }
    
}
