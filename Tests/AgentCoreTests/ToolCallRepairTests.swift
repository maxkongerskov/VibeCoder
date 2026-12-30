import XCTest
@testable import AgentCore

final class ToolCallRepairTests: XCTestCase {

    private let known: Set<String> = [
        "read_file", "write_file", "run_shell", "list_directory", "grep_code", "glob_files",
        "delete_file", "move_file", "create_directory", "fetch_url", "cua_driver__apps"
    ]

    func testRepairsCommonAliasesCaseHyphensNamespacesAndTypos() {
        XCTAssertEqual(ToolCallRepair.canonicalToolName("read", known: known), "read_file")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("Read-File", known: known), "read_file")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("functions.write_file", known: known), "write_file")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("bash", known: known), "run_shell")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("read_fiel", known: known), "read_file")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("cua_driver__apps", known: known), "cua_driver__apps")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("cua_driver__typo", known: known), "cua_driver__typo")
        XCTAssertEqual(ToolCallRepair.canonicalToolName("mystery_tool", known: known), "mystery_tool")
    }

    func testRepairsMalformedArgumentShapesWithoutTouchingValidJSON() {
        let valid = #"{"path":"hello.txt"}"#
        XCTAssertEqual(ToolCallRepair.repairArguments(valid), .init(json: valid, repaired: false))

        let comma = ToolCallRepair.repairArguments(#"{"path":"hello.txt",}"#)
        XCTAssertTrue(comma.repaired)
        XCTAssertEqual(comma.json, #"{"path":"hello.txt"}"#)

        let fenced = ToolCallRepair.repairArguments("```json\n{\"path\":\"hello.txt\"}\n```")
        XCTAssertTrue(fenced.repaired)
        XCTAssertEqual(fenced.json, #"{"path":"hello.txt"}"#)

        let doubleEncoded = ToolCallRepair.repairArguments(#""{\"path\":\"hello.txt\"}""#)
        XCTAssertTrue(doubleEncoded.repaired)
        XCTAssertEqual(doubleEncoded.json, #"{"path":"hello.txt"}"#)

        let prose = ToolCallRepair.repairArguments(#"Sure, here it is: {"path":"hello.txt",} thanks"#)
        XCTAssertTrue(prose.repaired)
        XCTAssertEqual(prose.json, #"{"path":"hello.txt"}"#)

        let unquoted = ToolCallRepair.repairArguments(#"{path:"hello.txt",}"#)
        XCTAssertTrue(unquoted.repaired)
        XCTAssertEqual(unquoted.json, #"{"path":"hello.txt"}"#)

        let single = ToolCallRepair.repairArguments("{'path':'hello.txt'}")
        XCTAssertTrue(single.repaired)
        XCTAssertEqual(single.json, #"{"path":"hello.txt"}"#)

        let impossible = ToolCallRepair.repairArguments("not json at all")
        XCTAssertFalse(impossible.repaired)
        XCTAssertEqual(impossible.json, "not json at all")
    }
    func testRecoveryCorpusCoversMalformedArgumentMatrix() {
        func object(_ text: String) -> [String: Any]? {
            guard let data = text.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        // 30 malformed encodings seen across OpenAI-compatible local/cloud model outputs.
        // Every case must either repair to a valid object (counted in repairedCases) or be
        // rejected safely with the original text preserved for the normal nudge path.
        let malformed: [(String, Bool)] = [
            (#"{"path":"a.txt",}"#, true),
            (#"{"path":"a.txt","n":1,}"#, true),
            (#"{"items":["a","b",]}"#, true),
            (#"{"items":[{"path":"a.txt",},],}"#, true),
            ("```json\n{\"path\":\"a.txt\"}\n```", true),
            ("```\n{\"path\":\"a.txt\"}\n```", true),
            ("prefix {\"path\":\"a.txt\"} suffix", true),
            ("It is {\"path\":\"a.txt\"} thanks", true),
            (#""{\"path\":\"a.txt\"}""#, true),
            (#""{\"path\":\"a.txt\",}""#, true),
            ("{'path':'a.txt'}", true),
            ("{'path':'a.txt','n':2,}", true),
            ("{path:\"a.txt\"}", true),
            ("{path:\"a.txt\",n:2,}", true),
            ("{ \"path\" : \"a.txt\", }", true),
            ("{\n  \"path\": \"a.txt\",\n}", true),
            ("{\u{201C}path\u{201D}:\u{201C}a.txt\u{201D}}", true),
            ("<tool_call>{\"path\":\"a.txt\",}</tool_call>", true),
            ("<function=read_file>{\"path\":\"a.txt\"}</function>", true),
            (#"[TOOL_CALL]{"path":"a.txt"}[/TOOL_CALL]"#, true),
            ("```json\n{\n \"path\": \"a.txt\",\n}\n```", true),
            (#"{"path":"a.txt""#, true),
            (#"{"path":"a.txt","n":1"#, true),
            (#"{"a":{"b":"c"}"#, true),
            (#"{"path":"a.txt" "n":1}"#, true),
            ("{ 'path' : 'a.txt' }", true),
            (#"{"path":"a.txt"}"#, false),
            ("{\t\"path\"\t:\t\"a.txt\"\t}", false),
            ("{ \"path\": \"a.txt\" }", false),
            ("prefix {\"path\":\"a.txt\",\"n\":2,} suffix", true)
        ]
        XCTAssertGreaterThanOrEqual(malformed.count, 30)
        var repairedCount = 0
        for (index, entry) in malformed.enumerated() {
            let (raw, expectRepair) = entry
            let repaired = ToolCallRepair.repairArguments(raw)
            XCTAssertNotNil(object(repaired.json), "case \(index) did not yield an object: \(raw) -> \(repaired.json)")
            XCTAssertEqual(repaired.repaired, expectRepair, "case \(index) repair flag: \(raw)")
            if expectRepair { repairedCount += 1 }
        }
        XCTAssertGreaterThanOrEqual(repairedCount, 27)
        XCTAssertEqual(object(ToolCallRepair.repairArguments(#"{"path":"a.txt","n":1,}"#).json)?["n"] as? Int, 1)
        XCTAssertEqual(object(ToolCallRepair.repairArguments(#"{"a":{"b":"c"}"#).json)?["a"] as? [String: String], ["b": "c"])
        XCTAssertEqual(object(ToolCallRepair.repairArguments("{\u{201C}path\u{201D}:\u{201C}a.txt\u{201D}}").json)?["path"] as? String, "a.txt")

        // Valid whitespace forms remain valid objects.
        for raw in ["{ \"path\": \"a.txt\", }", "{\n \"path\" : \"a.txt\"\n}"] {
            let result = ToolCallRepair.repairArguments(raw)
            XCTAssertEqual(object(result.json)?["path"] as? String, "a.txt", "invalid result for \(raw)")
        }
        // Truly broken input is left unchanged so the normal tool-error/nudge path handles it.
        for broken in ["", "{", "not json", "[1, 2]", #"{"a": }"#, "null", "true"] {
            let result = ToolCallRepair.repairArguments(broken)
            XCTAssertEqual(result.repaired, false, "unexpected repair for \(broken)")
            XCTAssertEqual(result.json, broken == "" ? "{}" : broken)
        }
    }

    func testCanonicalNameCorpusHandlesAliasesAndKeepsUnknownAndMCPNames() {
        let cases: [(String, String)] = [
            ("read_file", "read_file"), ("read", "read_file"), ("Read-File", "read_file"),
            ("functions.write_file", "write_file"), ("bash", "run_shell"), ("shell", "run_shell"),
            ("execute_command", "run_shell"), ("run_command", "run_shell"), ("ls", "list_directory"),
            ("list", "list_directory"), ("list_files", "list_directory"), ("grep", "grep_code"),
            ("glob", "glob_files"), ("rm", "delete_file"), ("mv", "move_file"),
            ("mkdir", "create_directory"), ("fetch", "fetch_url"), ("web_fetch", "fetch_url"),
            ("read_fiel", "read_file"), ("write-fil", "write_file"), ("run_shel", "run_shell"),
            ("delete_fil", "delete_file"), ("move_fil", "move_file"),
            ("cua_driver__apps", "cua_driver__apps"), ("plugin__tool", "plugin__tool"),
            ("mystery_tool", "mystery_tool"), ("", ""), ("READ_FILE", "read_file"),
            ("functions.read_file", "read_file"), ("tool.read", "read_file")
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(ToolCallRepair.canonicalToolName(raw, known: known), expected, "for \(raw)")
        }
    }
}
