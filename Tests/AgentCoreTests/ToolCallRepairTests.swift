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
}
