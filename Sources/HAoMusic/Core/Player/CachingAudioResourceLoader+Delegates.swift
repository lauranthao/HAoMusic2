import AVFoundation
import Foundation

extension CachingAudioResourceLoader: AVAssetResourceLoaderDelegate {
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        delegateQueue.addOperation { [weak self] in
            self?.startLoading(loadingRequest)
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        delegateQueue.addOperation { [weak self] in
            guard let self,
                  let pending = self.pendingRequests[ObjectIdentifier(loadingRequest)] else { return }
            self.pendingRequests.removeValue(forKey: ObjectIdentifier(loadingRequest))
            if let taskID = pending.directTaskIdentifier,
               let networkTask = self.pendingTasks.removeValue(forKey: taskID) {
                networkTask.task?.cancel()
            }
            if self.pendingRequests.isEmpty {
                self.cancelNetworkTasks()
            }
            self.finishCacheIfReady()
        }
    }
}

extension CachingAudioResourceLoader: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let networkTask = pendingTasks[dataTask.taskIdentifier] else {
            completionHandler(.cancel)
            return
        }
        receiveResponse(response, for: networkTask, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let networkTask = pendingTasks[dataTask.taskIdentifier] else { return }
        receive(data, for: networkTask)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let networkTask = pendingTasks[task.taskIdentifier] else { return }
        complete(networkTask, error: error)
    }
}
