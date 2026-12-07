import Combine
import Foundation

class WhisperDownloadDelegate: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    private let progressCallback: (Double) -> Void
    private var expectedContentLength: Int64 = 0
    var completionHandler: ((URL?, Error?) -> Void)?
    /// Given the resume data of a failed transfer; returns true when it
    /// started a follow-up task, so the failure must not be reported.
    var resumeHandler: ((Data) -> Bool)?
    weak var downloadTask: URLSessionDownloadTask?
    
    init(progressCallback: @escaping (Double) -> Void) {
        self.progressCallback = progressCallback
        super.init()
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let error = Self.validationError(for: downloadTask.response) {
            completionHandler?(nil, error)
            return
        }
        // A truncated body (proxy, captive portal) must not become a "model".
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? nil
        if let error = Self.sizeError(actual: size, expected: expectedContentLength) {
            completionHandler?(nil, error)
            return
        }
        completionHandler?(location, nil)
    }
    
    static func sizeError(actual: Int64?, expected: Int64) -> Error? {
        guard expected > 0, let actual, actual != expected else { return nil }
        return NSError(
            domain: "WhisperModelManager",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "The downloaded model is incomplete (\(actual) of \(expected) bytes). Please try again."]
        )
    }
    
    static func validationError(for response: URLResponse?) -> Error? {
        guard let httpResponse = response as? HTTPURLResponse,
              !(200...299).contains(httpResponse.statusCode) else {
            return nil
        }
        return NSError(
            domain: "WhisperModelManager",
            code: httpResponse.statusCode,
            userInfo: [NSLocalizedDescriptionKey: "Model server returned HTTP \(httpResponse.statusCode). Please try again later."]
        )
    }
    
    static func progressFraction(totalBytesWritten: Int64, expectedContentLength: Int64) -> Double? {
        guard expectedContentLength > 0 else { return nil }
        return min(Double(totalBytesWritten) / Double(expectedContentLength), 1.0)
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if expectedContentLength <= 0 {
            expectedContentLength = totalBytesExpectedToWrite
        }
        guard let progress = Self.progressFraction(totalBytesWritten: totalBytesWritten, expectedContentLength: expectedContentLength) else {
            return
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.progressCallback(progress)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        // Continue an interrupted multi-gigabyte transfer instead of
        // restarting it from zero.
        if (error as? URLError)?.code != .cancelled,
           let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
           resumeHandler?(resumeData) == true {
            return
        }
        completionHandler?(nil, error)
    }
}

class WhisperModelManager {
    static let shared = WhisperModelManager()
    
    private let modelsDirectoryName = "whisper-models"
    private var activeDownloadTasks: [String: URLSessionDownloadTask] = [:]
    private let downloadTasksLock = NSLock()
    
    var modelsDirectory: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let modelsDirectory = applicationSupport.appendingPathComponent(Bundle.main.bundleIdentifier!).appendingPathComponent(modelsDirectoryName)
        return modelsDirectory
    }
    
    private init() {
        createModelsDirectoryIfNeeded()
        copyDefaultModelIfNeeded()
    }
    
    private func createModelsDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        } catch {
            print("Failed to create models directory: \(error)")
        }
    }
    
    private func copyDefaultModelIfNeeded() {
        let defaultModelName = "ggml-tiny.en.bin"
        let destinationURL = modelsDirectory.appendingPathComponent(defaultModelName)
        
        // Check if model already exists
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            return
        }
        
        // Look for the model in the bundle
        if let bundleURL = Bundle.main.url(forResource: "ggml-tiny.en", withExtension: "bin") {
            do {
                try FileManager.default.copyItem(at: bundleURL, to: destinationURL)
                print("Copied default model to: \(destinationURL.path)")
            } catch {
                print("Failed to copy default model: \(error)")
            }
        }
    }

    // Call this on every startup to ensure at least one model is present
    public func ensureDefaultModelPresent() {
        let defaultModelName = "ggml-tiny.en.bin"
        let destinationURL = modelsDirectory.appendingPathComponent(defaultModelName)
        if !FileManager.default.fileExists(atPath: destinationURL.path) {
            copyDefaultModelIfNeeded()
        }
    }
    
    func getAvailableModels() -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: modelsDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "bin" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            print("Failed to get available models: \(error)")
            return []
        }
    }
    
    // Download model with progress callback using delegate
    func downloadModel(url: URL, name: String, progressCallback: @escaping (Double) -> Void) async throws {
        let destinationURL = modelsDirectory.appendingPathComponent(name)
        
        // Check if model already exists
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            print("Model already exists at: \(destinationURL.path)")
            DispatchQueue.main.async {
                progressCallback(1.0)
            }
            return
        }
        
        print("Starting model download:")
        print("- URL: \(url.absoluteString)")
        print("- Destination: \(destinationURL.path)")
        
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = WhisperDownloadDelegate(progressCallback: progressCallback)
            let configuration = URLSessionConfiguration.default
            configuration.waitsForConnectivity = true
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 24 * 60 * 60
            
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: .main)
            print("Initiating download...")
            
            // Create a download task without completion handler
            // Replaced by the follow-up task when a transfer is resumed.
            var downloadTask = session.downloadTask(with: url)
            delegate.downloadTask = downloadTask
            var resumeAttempts = 0
            delegate.resumeHandler = { [weak self, weak delegate] resumeData in
                guard let self, resumeAttempts < 5 else { return false }
                self.downloadTasksLock.lock()
                defer { self.downloadTasksLock.unlock() }
                guard self.activeDownloadTasks[name] === downloadTask else { return false }
                resumeAttempts += 1
                let next = session.downloadTask(withResumeData: resumeData)
                self.activeDownloadTasks[name] = next
                downloadTask = next
                delegate?.downloadTask = next
                next.resume()
                print("Resuming interrupted download (attempt \(resumeAttempts))")
                return true
            }
            
            // Store task for cancellation
            downloadTasksLock.lock()
            activeDownloadTasks[name] = downloadTask
            downloadTasksLock.unlock()
            
            // Add completion handling to delegate
            delegate.completionHandler = { [weak self] location, error in
                session.finishTasksAndInvalidate()
                
                // Remove task from active downloads
                self?.downloadTasksLock.lock()
                let isCurrent = self?.activeDownloadTasks[name] === downloadTask
                if isCurrent { self?.activeDownloadTasks.removeValue(forKey: name) }
                self?.downloadTasksLock.unlock()
                guard isCurrent else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                
                // Check if cancelled
                if let error = error as? URLError, error.code == .cancelled {
                    print("Download cancelled")
                    continuation.resume(throwing: CancellationError())
                    return
                }
                
                if let error = error {
                    print("Download failed with error: \(error)")
                    continuation.resume(throwing: error)
                    return
                }
                
                guard let location = location else {
                    let error = NSError(domain: "WhisperModelManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No download URL received"])
                    continuation.resume(throwing: error)
                    return
                }
                
                do {
                    print("Download completed. Moving file to destination...")
                    try FileManager.default.moveItem(at: location, to: destinationURL)
                    print("Model successfully saved to: \(destinationURL.path)")
                    
                    DispatchQueue.main.async {
                        progressCallback(1.0)
                    }
                    
                    continuation.resume(returning: ())
                } catch {
                    print("Failed to move downloaded file: \(error)")
                    continuation.resume(throwing: error)
                }
            }
            
            downloadTask.resume()
        }
    }
    
    // Cancel download task
    func cancelDownload(name: String) {
        downloadTasksLock.lock()
        defer { downloadTasksLock.unlock() }
        
        if let task = activeDownloadTasks[name] {
            task.cancel()
            activeDownloadTasks.removeValue(forKey: name)
            print("Cancelled download for: \(name)")
        }
    }
    
    // Check if specific model is downloaded
    func isModelDownloaded(name: String) -> Bool {
        let modelPath = modelsDirectory.appendingPathComponent(name).path
        return FileManager.default.fileExists(atPath: modelPath)
    }
}
