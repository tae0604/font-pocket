import Foundation
import AppKit
import FontPocketCore

@MainActor enum MacUpdates{
    static let currentVersion = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.3.1"
    static func t(_ ko:String,_ en:String)->String { (UserDefaults.standard.string(forKey:"language") ?? (Locale.preferredLanguages.first?.hasPrefix("ko")==true ? "ko":"en")) == "ko" ? ko:en }
    typealias Asset=MacReleaseCatalog.Asset
    typealias Release=MacReleaseCatalog.Release
    static func version(_ asset:Asset)->String? { MacReleaseCatalog.version(asset.name) }
    static func latest() async throws -> (Release,Asset,Asset)? {
        let data=try await HTTPClient.get(URL(string:"https://api.github.com/repos/tae0604/font-pocket/releases?per_page=100")!)
        let releases=try JSONDecoder().decode([Release].self,from:data)
        guard let candidate=MacReleaseCatalog.latest(releases) else { return nil }
        return (candidate.release,candidate.app,candidate.checksum)
    }
    static func check() async throws -> (message:String, available:Bool) {
        guard let (_,asset,_)=try await latest(), let available=version(asset) else {
            return (t("macOS 정식 업데이트가 아직 없습니다.","No stable macOS release is available yet."),false)
        }
        guard available.compare(currentVersion,options:.numeric) == .orderedDescending else {
            return (t("최신 버전입니다. macOS \(currentVersion)","Up to date. macOS \(currentVersion)"),false)
        }
        return (t("macOS \(available) 업데이트를 사용할 수 있습니다.","macOS \(available) is available."),true)
    }
    static func installLatest(model:AppModel) async throws {
        guard !model.hasUnsavedLibraryEdits else { throw PocketError(t("편집 중인 메모·모음 변경을 저장한 뒤 업데이트하세요.","Save your note/collection edits before updating.")) }
        guard let (release,asset,sidecar)=try await latest() else{throw PocketError(t("SHA-256 검사 파일이 포함된 macOS 정식 배포본이 아직 없습니다.","No stable macOS release with a SHA-256 checksum is available."))}
        guard let available=version(asset),available.compare(currentVersion,options:.numeric) == .orderedDescending else{throw PocketError(t("이미 최신 버전입니다.","Already up to date."))}
        guard [asset,sidecar].allSatisfy({$0.browser_download_url.host=="github.com" && $0.browser_download_url.path.hasPrefix("/tae0604/font-pocket/releases/download/")}) else{throw PocketError("Untrusted update source")}
        let alert=NSAlert();alert.messageText="Font Pocket \(release.tag_name)";alert.informativeText=t("업데이트를 다운로드·검증한 뒤 앱을 교체하고 다시 시작할까요?","Download, verify, install and restart?");alert.addButton(withTitle:t("업데이트","Update"));alert.addButton(withTitle:t("취소","Cancel"));guard alert.runModal() == .alertFirstButtonReturn else{return}
        let bytes=try await HTTPClient.get(asset.browser_download_url,maximum:200*1024*1024)
        guard bytes.count==asset.size else{throw PocketError("Update size mismatch")}
        let expected=String(decoding:try await HTTPClient.get(sidecar.browser_download_url,maximum:4096),as:UTF8.self).split(whereSeparator:{$0.isWhitespace}).first.map(String.init) ?? ""
        let work=FileManager.default.temporaryDirectory.appendingPathComponent("FontPocket-Update-"+UUID().uuidString);try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        var retained=false
        defer { if !retained { try? FileManager.default.removeItem(at:work) } }
        let zip=work.appendingPathComponent("update.zip");try bytes.write(to:zip)
        guard expected.count==64,try FontReader.hash(zip)==expected.lowercased() else{throw PocketError("Update SHA-256 verification failed")}
        try ArchivePolicy.validate(bytes);_ = try await ProcessRunner.run("/usr/bin/unzip",["-qq",zip.path,"-d",work.path])
        let candidate=work.appendingPathComponent("Font Pocket.app")
        _ = try await ProcessRunner.run("/usr/bin/codesign",["--verify","--deep","--strict",candidate.path])
        guard let info=Bundle(url:candidate),info.bundleIdentifier=="io.github.tae0604.font-pocket",info.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String==available else{throw PocketError("Unexpected update app identity or version")}
        let target=Bundle.main.bundleURL
        let currentSignature=try await ProcessRunner.run("/usr/bin/codesign",["-dv",target.path])
        let currentTeam=currentSignature.split(separator:"\n").first { $0.hasPrefix("TeamIdentifier=") }?.dropFirst("TeamIdentifier=".count)
        guard let team=currentTeam, team.count==10, team.allSatisfy({$0.isASCII && ($0.isUppercase || $0.isNumber)}) else {
            throw PocketError(t("이 빌드에서는 배포 페이지에서 새 버전을 받아 설치하세요.","Install the new version from the release page for this build."))
        }
        let requirement="anchor apple generic and identifier \"io.github.tae0604.font-pocket\" and certificate leaf[subject.OU] = \"\(team)\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        _ = try await ProcessRunner.run("/usr/bin/codesign",["--verify","--deep","--strict","-R=\(requirement)",candidate.path])
        _ = try await ProcessRunner.run("/usr/sbin/spctl",["--assess","--type","execute",candidate.path])
        guard target.pathExtension=="app",FileManager.default.isWritableFile(atPath:target.deletingLastPathComponent().path) else {
            throw PocketError(t("앱이 있는 폴더에 쓸 수 없습니다. 응용 프로그램으로 옮기거나 배포 페이지에서 수동으로 설치하세요.","Move the app to a writable Applications folder or install the update manually from the release page."))
        }
        let script=work.appendingPathComponent("install.sh")
        let body="""
        #!/bin/sh
        attempts=0
        while kill -0 "$1" 2>/dev/null; do
          attempts=$((attempts+1))
          if [ "$attempts" -ge 45 ]; then exit 1; fi
          sleep 1
        done
        stage=$(/usr/bin/mktemp -d "${2%/*}/.FontPocket-Update.XXXXXX") || exit 1
        if /usr/bin/ditto "$3" "$stage/New.app" &&
           /usr/bin/codesign --verify --deep --strict "$stage/New.app" &&
           /bin/mv "$2" "$stage/Previous.app"; then
          if /bin/mv "$stage/New.app" "$2" && /usr/bin/open -n "$2"; then
            /bin/rm -rf "$stage" "${3%/*}"
            exit 0
          fi
          if [ -e "$2" ]; then /bin/mv "$2" "$stage/Failed.app" || exit 1; fi
          /bin/mv "$stage/Previous.app" "$2" || exit 1
          /usr/bin/open -n "$2"
        fi
        /bin/rm -rf "$stage" "${3%/*}"
        """
        try body.write(to:script,atomically:true,encoding:.utf8);try Task.checkCancellation()
        let process=Process();process.executableURL=URL(fileURLWithPath:"/bin/sh");process.arguments=[script.path,String(ProcessInfo.processInfo.processIdentifier),target.path,candidate.path];try process.run()
        retained=true
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3){NSApp.terminate(nil)}
    }
}

extension AppModel {
    func checkForUpdates(automatic:Bool=false) async {
        do {
            let result=try await MacUpdates.check()
            updateStatus=result.message
            updateAvailable=result.available
            UserDefaults.standard.set(Date(),forKey:"lastUpdateCheck")
        } catch is CancellationError {
            updateStatus=t("업데이트 확인을 중지했습니다.","Update check stopped.")
        } catch {
            updateStatus=t("업데이트 확인 실패 · ","Update check failed · ")+error.localizedDescription
            if !automatic { record(updateStatus) }
        }
    }
}
