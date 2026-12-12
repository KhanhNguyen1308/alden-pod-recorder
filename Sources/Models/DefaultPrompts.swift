import Foundation

enum DefaultPrompts {
    /// 20 neutral Vietnamese prompts (robot commands, numbers, units, wake word "an đen").
    /// Zero infrastructure/service names, ports, paths, or IPs.
    static let items: [PromptItem] = [
        PromptItem(templateId: "T01", promptId: "P001", text: "an đen bắt đầu ghi nhận dữ liệu"),
        PromptItem(templateId: "T02", promptId: "P002", text: "an đen tạm dừng chế độ nghe"),
        PromptItem(templateId: "T03", promptId: "P003", text: "an đen tiếp tục hoạt động bình thường"),
        PromptItem(templateId: "T04", promptId: "P004", text: "an đen báo cáo trạng thái pin hiện tại"),
        PromptItem(templateId: "T05", promptId: "P005", text: "an đen tăng âm lượng lên bảy mươi phần trăm"),
        PromptItem(templateId: "T06", promptId: "P006", text: "an đen giảm âm lượng xuống bốn mươi phần trăm"),
        PromptItem(templateId: "T07", promptId: "P007", text: "an đen đặt hẹn giờ sau mười lăm phút"),
        PromptItem(templateId: "T08", promptId: "P008", text: "an đen đọc mã số tám không chín năm"),
        PromptItem(templateId: "T09", promptId: "P009", text: "an đen ghi nhớ con số một hai ba bốn"),
        PromptItem(templateId: "T10", promptId: "P010", text: "an đen đo khoảng cách một phẩy hai mét"),
        PromptItem(templateId: "T11", promptId: "P011", text: "an đen chuyển sang mức hai phẩy không mét"),
        PromptItem(templateId: "T12", promptId: "P012", text: "an đen bật đèn báo hiệu trong năm giây"),
        PromptItem(templateId: "T13", promptId: "P013", text: "an đen tắt đèn báo hiệu ngay bây giờ"),
        PromptItem(templateId: "T14", promptId: "P014", text: "an đen kiểm tra nhiệt độ phòng là hai mươi lăm độ"),
        PromptItem(templateId: "T15", promptId: "P015", text: "an đen lặp lại câu vừa rồi giúp tôi"),
        PromptItem(templateId: "T16", promptId: "P016", text: "an đen hủy lệnh đang thực hiện"),
        PromptItem(templateId: "T17", promptId: "P017", text: "an đen xác nhận kết quả số năm không bảy hai"),
        PromptItem(templateId: "T18", promptId: "P018", text: "an đen đánh dấu mẫu thu hiện tại bị lỗi"),
        PromptItem(templateId: "T19", promptId: "P019", text: "an đen chuyển sang câu kế tiếp trong danh sách"),
        PromptItem(templateId: "T20", promptId: "P020", text: "an đen kết thúc phiên làm việc hôm nay")
    ]

    /// Parse imported .txt (template_id|prompt_id|text) or .jsonl files.
    static func parseScript(from url: URL) throws -> [PromptItem] {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let content = try String(contentsOf: url, encoding: .utf8)
        let ext = url.pathExtension.lowercased()
        let lines = content.components(separatedBy: .newlines)
        var result: [PromptItem] = []

        let decoder = JSONDecoder()
        for (idx, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }

            if ext == "jsonl" || line.hasPrefix("{") {
                if let data = line.data(using: .utf8),
                   let obj = try? decoder.decode([String: String].self, from: data),
                   let text = obj["text"] ?? obj["content"],
                   !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    let tid = obj["template_id"] ?? String(format: "T%02d", idx + 1)
                    let pid = obj["prompt_id"] ?? String(format: "P%03d", idx + 1)
                    result.append(PromptItem(templateId: tid, promptId: pid, text: text.trimmingCharacters(in: .whitespaces)))
                }
            } else {
                let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                if parts.count == 3 && !parts[0].isEmpty && !parts[1].isEmpty && !parts[2].isEmpty {
                    result.append(PromptItem(templateId: parts[0], promptId: parts[1], text: parts[2]))
                }
            }
        }
        return result
    }
}
