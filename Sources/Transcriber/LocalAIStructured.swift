import Foundation

/// Model-provided IDs are validated before a draft is shown. Owners and dates must occur in cited evidence.
enum LocalAIStructured {
    private struct Statement: Decodable { let text: String; let sources: [String] }
    private struct Action: Decodable { let text: String; let owner: String?; let deadline: String?; let sources: [String] }
    private struct Notes: Decodable {
        let summary: [Statement]
        let decisions: [Statement]
        let action_items: [Action]
        let open_questions: [Statement]
    }
    private struct Answer: Decodable { let answer: String; let sources: [String]; let insufficient_evidence: Bool }

    private static var references: [String: Any] { ["type": "array", "items": ["type": "string"]] }
    private static var statement: [String: Any] {
        ["type": "object", "properties": ["text": ["type": "string"], "sources": references],
         "required": ["text", "sources"], "additionalProperties": false]
    }
    static var notesSchema: [String: Any] {
        var action = statement
        action["properties"] = ["text": ["type": "string"], "sources": references,
                                "owner": ["type": ["string", "null"]], "deadline": ["type": ["string", "null"]]]
        action["required"] = ["text", "sources", "owner", "deadline"]
        return ["type": "object", "properties": [
            "summary": ["type": "array", "items": statement],
            "decisions": ["type": "array", "items": statement],
            "action_items": ["type": "array", "items": action],
            "open_questions": ["type": "array", "items": statement]],
            "required": ["summary", "decisions", "action_items", "open_questions"], "additionalProperties": false]
    }
    static var answerSchema: [String: Any] {
        ["type": "object", "properties": ["answer": ["type": "string"], "sources": references,
                                           "insufficient_evidence": ["type": "boolean"]],
         "required": ["answer", "sources", "insufficient_evidence"], "additionalProperties": false]
    }

    static func renderNotes(_ raw: String, evidence: [AISource]) throws -> String {
        let notes = try JSONDecoder().decode(Notes.self, from: Data(raw.utf8))
        let known = Dictionary(uniqueKeysWithValues: evidence.map { ($0.id, $0.text) })
        func row(_ text: String, _ sources: [String]) throws -> String {
            try check(sources, known: Set(known.keys), required: true)
            try validateInlineReferences(text, known: Set(known.keys))
            return "- \(text) " + sources.map { "[\($0)]" }.joined(separator: " ")
        }
        var result = "## Summary\n"
        result += try notes.summary.map { try row($0.text, $0.sources) }.joined(separator: "\n")
        result += "\n\n## Decisions\n"
        if notes.decisions.isEmpty { result += "None explicitly recorded." }
        else { result += try notes.decisions.map { try row($0.text, $0.sources) }.joined(separator: "\n") }
        result += "\n\n## Action items\n"
        result += try notes.action_items.map { action in
            let quoted = action.sources.compactMap { known[$0] }.joined(separator: " ").lowercased()
            let owner = action.owner.flatMap { quoted.contains($0.lowercased()) && !$0.isEmpty ? $0 : nil }
            let deadline = action.deadline.flatMap { quoted.contains($0.lowercased()) && !$0.isEmpty ? $0 : nil }
            let details = [owner.map { "Owner: \($0)" }, deadline.map { "Due: \($0)" }].compactMap { $0 }.joined(separator: " · ")
            return try row(action.text + (details.isEmpty ? "" : " (\(details))"), action.sources)
        }.joined(separator: "\n")
        if notes.action_items.isEmpty { result += "None explicitly recorded." }
        result += "\n\n## Open questions\n"
        result += try notes.open_questions.map { try row($0.text, $0.sources) }.joined(separator: "\n")
        if notes.open_questions.isEmpty { result += "None explicitly recorded." }
        return result
    }

    static func renderAnswer(_ raw: String, evidence: [AISource]) throws -> String {
        let answer = try JSONDecoder().decode(Answer.self, from: Data(raw.utf8))
        let known = Set(evidence.map(\.id))
        try check(answer.sources, known: known, required: !answer.insufficient_evidence)
        try validateInlineReferences(answer.answer, known: known)
        if answer.insufficient_evidence {
            return "The supplied transcript passages do not contain enough evidence to answer this question."
        }
        return answer.answer + "\n\n" + answer.sources.map { "[\($0)]" }.joined(separator: " ")
    }

    static func validateInlineReferences(_ text: String, known: Set<String>) throws {
        let pattern = try NSRegularExpression(pattern: #"\[((?:S|F)[0-9]+(?:P[0-9]+)?)\]"#)
        let ns = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            try check([ns.substring(with: match.range(at: 1))], known: known, required: false)
        }
    }

    private static func check(_ sources: [String], known: Set<String>, required: Bool) throws {
        guard (!required || !sources.isEmpty), sources.allSatisfy(known.contains) else {
            throw LocalAIError.message("The model returned a missing or unknown source reference. Try again with a stronger local instruction model.")
        }
    }
}
