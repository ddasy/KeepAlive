import Foundation

extension TestSuite {
    func testAntigravityUsage() {
        // 实测 agy 1.5.19 `-p "/usage" --output-format json` 输出（截取 command.data 相关字段）
        let sample = """
        {"conversation_id":"","status":"SUCCESS","response":"…","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9692000150680542,"reset_time":"2026-12-07T13:22:09Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
            {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.25,"reset_time":"2026-11-30T18:00:00Z"}]}]}}}
        """
        guard let quotas = AntigravityUsage.parse("warning line\n" + sample + "\n") else {
            check(false, "Antigravity usage parses agy JSON with surrounding noise")
            return
        }
        check(quotas.map(\.id) == ["gemini-weekly", "3p-5h", "3p-weekly"], "Antigravity keeps group order and puts 5h before weekly")
        check(quotas.map(\.title) == ["Gemini · 周限", "Claude · 5小时", "Claude · 周限"], "Antigravity group titles are shortened")
        check(abs((quotas[0].usedPercent ?? -1) - 3.08) < 0.01, "Antigravity converts remaining fraction to used percent")
        check(quotas[1].usedPercent == 75, "Antigravity 5h used percent")
        check(quotas[0].resetsAt == parseISO("2026-12-07T13:22:09Z"), "Antigravity reset time parsed")
        check(quotas[2].resetsAt == nil, "Antigravity epoch reset means not started")

        check(AntigravityUsage.parse("") == nil, "Antigravity empty output fails")
        check(AntigravityUsage.parse(#"{"status":"ERROR","command":{"data":{"groups":[]}}}"#) == nil, "Antigravity error status fails")
        check(AntigravityUsage.parse(#"{"status":"SUCCESS","command":{"data":{"groups":[]}}}"#) == nil, "Antigravity no buckets fails")
        check(AntigravityUsage.windowKind("monthly", name: "Monthly") == .other("Monthly"), "Antigravity unknown window keeps name")

        // 失败不清空上次数据；恢复后清掉错误
        let store = Store(preferences: defaults, monitoring: false)
        store.applyAntigravityResult(output: sample, code: 0, timedOut: false)
        check(store.antigravityQuotas.count == 3 && store.antigravityError == nil && store.antigravityQueriedAt != nil,
              "Antigravity success stores quotas")
        store.applyAntigravityResult(output: "", code: 1, timedOut: false)
        check(store.antigravityQuotas.count == 3 && store.antigravityError != nil, "Antigravity failure keeps last quotas")
        store.applyAntigravityResult(output: "", code: -1, timedOut: true)
        check(store.antigravityError == "查询超时", "Antigravity timeout reported")
        store.applyAntigravityResult(output: sample, code: 0, timedOut: false)
        check(store.antigravityError == nil, "Antigravity recovery clears error")
    }
}
