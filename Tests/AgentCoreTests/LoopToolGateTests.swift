//
//  LoopToolGateTests.swift
//
//  Loop turn roles decide which tools the assembler may offer.
//  The denial is in the schema path, not in a prompt.
//

import XCTest
@testable import AgentCore

final class LoopToolGateTests: XCTestCase {

    private let taskTools = ["task", "get_task_output", "wait_tasks", "kill_task"]
    private let codingTools = ["write_file", "edit_file", "apply_patch", "run_shell"]

    func testUserFacingKeepsCodingToolsAndDropsTaskTools() async {
        await ToolRegistry.shared.registerBuiltins()
        let config = AgentLoop.Configuration(disabledToolNames: [])
        let registered = await ToolRegistry.shared.registeredNames()
        XCTAssertTrue(registered.isSuperset(of: Set(codingTools + taskTools)))
        XCTAssertTrue(config.disabledToolNames.isDisjoint(with: taskTools))

        let schemas = await ToolSchemaAssembler.baseSchemas(
            registry: .shared,
            conversation: Conversation(),
            config: config,
            role: .userFacing)
        let names = Set(schemas.map(\.name))
        for tool in codingTools {
            XCTAssertTrue(names.contains(tool), tool)
        }
        for tool in taskTools {
            XCTAssertFalse(names.contains(tool), tool)
        }

        let defaultSchemas = await ToolSchemaAssembler.baseSchemas(
            registry: .shared,
            conversation: Conversation(),
            config: config)
        XCTAssertEqual(Set(defaultSchemas.map(\.name)), names)
    }

    func testWorkerKeepsShellAndWriteAndDropsTaskTools() async {
        await ToolRegistry.shared.registerBuiltins()
        let config = AgentLoop.Configuration(disabledToolNames: [])
        let schemas = await ToolSchemaAssembler.baseSchemas(
            registry: .shared,
            conversation: Conversation(),
            config: config,
            role: .worker)
        let names = Set(schemas.map(\.name))
        XCTAssertTrue(names.contains("write_file"))
        XCTAssertTrue(names.contains("run_shell"))
        for tool in taskTools {
            XCTAssertFalse(names.contains(tool), tool)
        }
        XCTAssertFalse(LoopToolGate.denies(tool: "write_file", role: .worker))
    }

    func testOrchestratorAndWorkerShareTheHarnessToolSet() async {
        await ToolRegistry.shared.registerBuiltins()
        let config = AgentLoop.Configuration(disabledToolNames: [])
        let injected = ToolSchema(
            name: "task",
            description: "injected task tool",
            parameters: .init(properties: [:]))
        let harnessTools = [
            "write_file", "edit_file", "apply_patch", "run_shell", "web_search", "fetch_url",
        ]
        let orchestrator = await ToolSchemaAssembler.baseSchemas(
            registry: .shared,
            conversation: Conversation(),
            config: config,
            mcpSchemas: [injected],
            role: .orchestrator)
        let worker = await ToolSchemaAssembler.baseSchemas(
            registry: .shared,
            conversation: Conversation(),
            config: config,
            mcpSchemas: [injected],
            role: .worker)
        let orchestratorNames = Set(orchestrator.map(\.name))
        let workerNames = Set(worker.map(\.name))
        XCTAssertFalse(orchestrator.isEmpty, "the orchestrator tool list is not empty")
        XCTAssertFalse(worker.isEmpty, "the worker tool list is not empty")
        XCTAssertEqual(orchestratorNames, workerNames, "tools are not given only to the worker")
        for tool in harnessTools {
            XCTAssertTrue(orchestratorNames.contains(tool), tool)
            XCTAssertTrue(workerNames.contains(tool), tool)
            XCTAssertFalse(LoopToolGate.denies(tool: tool, role: .orchestrator), tool)
            XCTAssertFalse(LoopToolGate.denies(tool: tool, role: .worker), tool)
        }
        for tool in taskTools {
            XCTAssertFalse(orchestratorNames.contains(tool), tool)
            XCTAssertFalse(workerNames.contains(tool), tool)
        }
    }

    func testTaskToolsAreDeniedOnEveryRoleEvenWhenEnabled() async {
        await ToolRegistry.shared.registerBuiltins()
        let config = AgentLoop.Configuration(disabledToolNames: [])
        let injected = taskTools.map {
            ToolSchema(name: $0, description: "injected \($0)", parameters: .init(properties: [:]))
        }
        let roles: [LoopTurnRole] = [.userFacing, .worker, .orchestrator]
        for role in roles {
            for tool in taskTools {
                XCTAssertTrue(LoopToolGate.denies(tool: tool, role: role), "\(role) \(tool)")
            }
            let schemas = await ToolSchemaAssembler.baseSchemas(
                registry: .shared,
                conversation: Conversation(),
                config: config,
                mcpSchemas: injected,
                role: role)
            let names = Set(schemas.map(\.name))
            XCTAssertTrue(names.isDisjoint(with: taskTools), "\(role)")
        }
    }
}
