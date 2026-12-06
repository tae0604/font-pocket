import Foundation

private final class HTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var wasCancelled = false
    private var data = Data()
    private let maximum: Int
    private var failure: Error?
    private var continuation: CheckedContinuation<(Data,URL), Error>?
    private var session: URLSession?
    init(maximum: Int) { self.maximum = maximum }
    func start(_ url: URL, continuation: CheckedContinuation<(Data,URL), Error>) {
        lock.lock(); defer { lock.unlock() }
        if wasCancelled { continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue("FontPocket-macOS", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request); self.task = task; task.resume()
    }
    func cancel() { lock.lock(); wasCancelled = true; task?.cancel(); lock.unlock() }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.expectedContentLength <= maximum else {
            failure = PocketError("The server rejected the request or the file is too large.")
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url=request.url, HTTPClient.validHTTPS(url) else { completionHandler(nil); return }
        completionHandler(request)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard data.count + chunk.count <= maximum else {
            failure = PocketError("The download exceeds the size limit."); dataTask.cancel(); return
        }
        data.append(chunk)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let cancelled = wasCancelled; let continuation = self.continuation; self.continuation = nil; lock.unlock()
        defer { session.finishTasksAndInvalidate(); self.session = nil }
        if cancelled { continuation?.resume(throwing: CancellationError()) }
        else if let error = failure ?? error { continuation?.resume(throwing: error) }
        else if let url=task.response?.url { continuation?.resume(returning:(data,url)) }
        else { continuation?.resume(throwing:PocketError("The server returned no response URL.")) }
    }
}

public enum HTTPClient {
    public static func get(_ url: URL, maximum: Int = 4*1024*1024) async throws -> Data {
        let result=try await fetch(url,maximum:maximum)
        return result.0
    }
    fileprivate static func validHTTPS(_ url:URL) -> Bool {
        url.scheme?.lowercased()=="https" && url.host?.isEmpty==false && url.user==nil && url.password==nil
    }
    fileprivate static func fetch(_ url:URL,maximum:Int=4*1024*1024) async throws -> (Data,URL) {
        guard validHTTPS(url) else {
            throw PocketError("Use an HTTPS font download address.")
        }
        let transfer = HTTPTransfer(maximum: maximum)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { transfer.start(url, continuation: $0) }
        }, onCancel: { transfer.cancel() })
    }
}

public enum FontDownloads {
    private actor PageBudget{var pages=Set<URL>();func take(_ url:URL)->Bool{guard pages.count<12,!pages.contains(url) else{return false};pages.insert(url);return true}}
    public static func relatedPages(_ url:URL) async throws->[DownloadCandidate]{
        let (data,base)=try await HTTPClient.fetch(url)
        let html=String(decoding:data,as:UTF8.self)
        var seen=Set<URL>()
        return links(in:html,base:base).filter{pair in
            guard pair.0 != url,seen.insert(pair.0).inserted else{return false}
            let label=(pair.1+" "+pair.0.path).lowercased()
            return label.contains("download") || label.contains("다운로드") || label.contains("font") || label.contains("서체") || label.contains("글꼴")
        }.prefix(12).map{DownloadCandidate(url:$0.0,name:$0.1.isEmpty ? $0.0.absoluteString:$0.1)}
    }
    public static func googleFamily(_ url: URL) -> String? {
        guard url.host?.lowercased() == "fonts.google.com", url.pathComponents.count >= 3,
              url.pathComponents[1] == "specimen" else { return nil }
        let family = url.pathComponents[2].lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return family.isEmpty ? nil : family
    }
    public static func links(in html: String, base: URL) -> [(URL, String)] {
        let cleaned = html.replacingOccurrences(of: "(?is)<(script|style)\\b[^>]*>.*?</\\1>", with: "", options: .regularExpression)
        let pattern = "(?is)<a\\b[^>]*?href\\s*=\\s*['\"]([^'\"]+)['\"][^>]*>(.*?)</a>"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = cleaned as NSString
        return regex.matches(in: cleaned, range: NSRange(location: 0, length: text.length)).compactMap { match in
            let raw = text.substring(with: match.range(at: 1)).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: raw, relativeTo: base)?.absoluteURL, HTTPClient.validHTTPS(url) else { return nil }
            let label = text.substring(with: match.range(at: 2)).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
            return (url, label)
        }
    }
    public static func resolve(_ url: URL) async throws -> [DownloadCandidate] {
        // These requested Noonnu listings use an outbound redirect. Published
        // creator links keep those listings usable when the redirect requires a browser.
        let components=url.pathComponents.filter { $0 != "/" }
        if ["noonnu.cc","www.noonnu.cc"].contains(url.host?.lowercased() ?? ""),
           components.count==2,components[0]=="font_page" {
            switch components[1] {
            case "694":
                return [DownloadCandidate(url:URL(string:"https://github.com/orioncactus/pretendard/releases/download/v1.3.9/Pretendard-1.3.9.zip")!,name:"Pretendard · TTF / OTF ZIP")]
            case "845":
                return ["ttf","otf","Variable-ttf"].map { format in
                    let name="SUIT-"+format+".zip"
                    return DownloadCandidate(url:URL(string:"https://github.com/sun-typeface/SUIT/releases/download/v2.0.5/"+name)!,name:name)
                }
            default:break
            }
        }
        if let family = googleFamily(url) {
            for section in ["ofl", "apache", "ufl"] {
                // Raw METADATA.pb avoids the public GitHub REST API's shared-IP
                // rate limit and lists the actual desktop font files.
                do{
                    let base=URL(string:"https://raw.githubusercontent.com/google/fonts/main/\(section)/\(family)/")!
                    let metadata=String(decoding:try await HTTPClient.get(base.appendingPathComponent("METADATA.pb")),as:UTF8.self)
                    let regex=try NSRegularExpression(pattern:"filename:\\s*\"([^\"]+)\"")
                    let string=metadata as NSString;var seen=Set<String>()
                    let choices=regex.matches(in:metadata,range:NSRange(location:0,length:string.length)).compactMap{match->DownloadCandidate? in
                        let name=string.substring(with:match.range(at:1))
                        guard !name.contains("/"),ArchivePolicy.safePath(name),FontReader.extensions.contains(URL(fileURLWithPath:name).pathExtension.lowercased()),seen.insert(name).inserted else{return nil}
                        return DownloadCandidate(url:base.appendingPathComponent(name),name:name)
                    }
                    if !choices.isEmpty{return choices.sorted{$0.name<$1.name}}
                }catch is CancellationError{throw CancellationError()}catch{}
                let endpoint = URL(string: "https://api.github.com/repos/google/fonts/contents/\(section)/\(family)")!
                do {
                    let data = try await HTTPClient.get(endpoint)
                    let files = try JSONDecoder().decode([GitHubFile].self, from: data)
                    let choices = files.compactMap { item -> DownloadCandidate? in
                        guard FontReader.extensions.contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()), let download = item.download_url else { return nil }
                        return DownloadCandidate(url: download, name: item.name)
                    }
                    if !choices.isEmpty { return choices.sorted { $0.name < $1.name } }
                } catch is CancellationError { throw CancellationError() } catch { continue }
            }
            throw PocketError("Google Fonts desktop files were not found for this family.")
        }
        return try await explore(url, depth: 0, visited: [],budget:PageBudget())
    }
    private struct GitHubFile: Decodable { let name: String; let download_url: URL? }
    private struct GitHubAsset: Decodable { let name: String; let browser_download_url: URL }
    private struct GitHubRelease: Decodable { let assets: [GitHubAsset] }
    private static func explore(_ url: URL, depth: Int, visited: Set<URL>,budget:PageBudget) async throws -> [DownloadCandidate] {
        try Task.checkCancellation()
        guard depth <= 3 && !visited.contains(url),await budget.take(url) else { return [] }
        let allowed = FontImporter.supported.union(["zip"])
        if allowed.contains(url.pathExtension.lowercased()) {
            return [DownloadCandidate(url: url, name: url.lastPathComponent)]
        }
        if url.host?.lowercased() == "github.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2 {
                var endpoint = "https://api.github.com/repos/\(parts[0])/\(parts[1])/releases/latest"
                if parts.count >= 5 && parts[2] == "releases" && parts[3] == "tag" {
                    endpoint = "https://api.github.com/repos/\(parts[0])/\(parts[1])/releases/tags/\(parts[4])"
                }
                let release = try JSONDecoder().decode(GitHubRelease.self, from: await HTTPClient.get(URL(string: endpoint)!))
                return release.assets.filter { allowed.contains(URL(fileURLWithPath: $0.name).pathExtension.lowercased()) }
                    .map { DownloadCandidate(url: $0.browser_download_url, name: $0.name) }
            }
        }
        let (data,base) = try await HTTPClient.fetch(url)
        guard let html = String(data: data, encoding: .utf8) else { throw PocketError("Cannot read the download page.") }
        let anchors = links(in: html, base: base)
        // Prefer the creator's actual desktop packages, not Noonnu's CSS/webfont previews.
        let direct = anchors.filter { allowed.contains($0.0.pathExtension.lowercased()) }
        if !direct.isEmpty {
            var seen = Set<URL>()
            return direct.filter { seen.insert($0.0).inserted }.map { DownloadCandidate(url: $0.0, name: $0.1.isEmpty ? $0.0.lastPathComponent : $0.1 + " · " + $0.0.lastPathComponent) }
        }
        var next = anchors.filter { pair in
            let text = pair.1.lowercased()
            return text.contains("다운로드") || text.contains("download") || pair.0.host == "github.com" && pair.0.path.contains("/releases")
        }
        if base.host == "noonnu.cc" {
            let outbound=base.path.hasSuffix("/go") ? base.path:base.path+"/go"
            next = next.filter { $0.0.host != "noonnu.cc" || $0.0.path==outbound }
        }
        var visited = visited; visited.insert(url)
        for (candidate, _) in next.prefix(5) {
            do {
                let result = try await explore(candidate, depth: depth+1, visited: visited,budget:budget)
                if !result.isEmpty { return result }
            } catch is CancellationError { throw CancellationError() } catch { continue }
        }
        throw PocketError("No desktop font download was found. Download the ZIP from the creator's site, then add it here.")
    }
    public static func download(_ choice: DownloadCandidate, into folder: URL) async throws -> URL {
        let data = try await HTTPClient.get(choice.url, maximum: ArchivePolicy.maximumCompressed)
        try Task.checkCancellation()
        var ext = choice.url.pathExtension.lowercased()
        if data.prefix(4) == Data([0x50,0x4b,0x03,0x04]) { ext = "zip" }
        else if [Data([0,1,0,0]),Data("true".utf8)].contains(Data(data.prefix(4))){ext="ttf"}
        else if data.prefix(4)==Data("OTTO".utf8){ext="otf"}
        else if data.prefix(4)==Data("ttcf".utf8){ext="ttc"}
        else if data.prefix(4)==Data("wOFF".utf8){ext="woff"}
        else if data.prefix(4)==Data("wOF2".utf8){ext="woff2"}
        guard FontImporter.supported.union(["zip"]).contains(ext) else { throw PocketError("The server did not return a supported font or ZIP file.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(UUID().uuidString + "." + ext)
        try data.write(to: file, options: .atomic)
        return file
    }
}
