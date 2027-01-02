import Foundation

@main
struct DiagnosticChecks {
    static func main() {
        let env = AirReportLogic.EnvironmentInfo(appVersion: "test", deviceModel: "iPhone16,2", osVersion: "27.3")
        for logs in [true, false] {
            let file = logs ? "NXForgeGG logs.zip" : AirReportLogic.reportFileName
            let subject = AirReportLogic.mailSubject(env: env, packCount: 0, includesLogs: logs)
            let body = AirReportLogic.mailBody(env: env, games: [], attachmentName: file, includesLogs: logs)
            precondition(subject.hasPrefix("NXForgeGG ") && body.contains("NXForgeGG") && body.contains(file))
            precondition(!(subject + body + file).lowercased().contains("ibuilder"))
        }
        precondition(AirReportLogic.formatReport(env: env, games: []).contains("# NXForgeGG AIR Report"))
        let old = "[iBuilderNX] IBUILDER-ffi ibuilder_run_chain -> 0"
        precondition(LogRedactor.redact(old) == "[NXForgeGG] NXForgeGG-ffi NXForgeGG_run_chain -> 0")
    }
}
