import Foundation

/// 历史记录导出（CSV / Anki TSV）。
///
/// 序列化逻辑从 HistoryStore.swift 拆出：HistoryStore 只负责镜像维护与持久化，
/// 导出只读内存镜像、不触碰数据库。调用方式不变（`HistoryStore.shared.exportCSV(...)`）。
/// 历史窗口自身的「所见即所得」文本拼装（ExportFormat.exportText）在 HistoryView.swift，不在这里。
extension HistoryStore {
    /// 标准 CSV：字段含逗号/引号/换行时按 RFC 4180 加引号转义。
    /// source 传 nil 导出全部；历史窗口传入当前筛选结果，做到「所见即所得」。
    func exportCSV(_ source: [HistoryEntry]? = nil) -> String {
        var lines = ["term,source,model,date,content"]
        let formatter = ISO8601DateFormatter()
        for entry in source ?? entries {
            let fields = [
                Self.csvField(entry.term),
                entry.source,
                entry.model ?? "",
                formatter.string(from: entry.date),
                Self.csvField(entry.content),
            ]
            lines.append(fields.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Anki 导入格式：TSV（正面=词条，背面=释义，换行转 <br>）。source 语义同 exportCSV
    func exportAnkiTSV(_ source: [HistoryEntry]? = nil) -> String {
        (source ?? entries).map { entry in
            let front = Self.tsvField(entry.term)
            let back = Self.tsvField(entry.content)
                .replacingOccurrences(of: "\n", with: "<br>")
            return "\(front)\t\(back)"
        }.joined(separator: "\n") + "\n"
    }

    /// CSV 字段转义：含逗号/引号/换行时用双引号包裹，内部引号翻倍
    private static func csvField(_ raw: String) -> String {
        guard raw.contains(",") || raw.contains("\"") || raw.contains("\n") else { return raw }
        return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// TSV 字段清洗：制表符替换为空格并去除首尾空白
    private static func tsvField(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
