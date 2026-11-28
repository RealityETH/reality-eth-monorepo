// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.20;

import {RealityETHBase} from "./RealityETHBase.t.sol";
import {IRealityETHCore} from "../src/interfaces/IRealityETHCore.sol";
import {IRealityETHCore_ERC20} from "../src/interfaces/IRealityETHCore_ERC20.sol";
import {AnswerType, Template, AskQuestionArgs} from "../src/RealityETHTypes.sol";

/// Minimal proof that the parametrized bytecode-deploy harness works:
/// deploy the committed creation bytecode for the selected version, then
/// exercise a state-changing call and a view through the interface.
contract SmokeTest is RealityETHBase {
    function test_bytecode_deployed() public view {
        assertGt(address(rc).code.length, 0, "contract has no runtime code");
    }

    function test_create_template_and_ask() public {
        uint32 timeout = 30;
        // Use a non-null arbitrator so the smoke passes on every version
        // (null arbitrators are a 3.0+ feature; covered in a gated test later).
        address arbitrator = address(0xA11CE);

        uint256 templateId;
        bytes32 questionId;
        if (versionNum >= 40) {
            // 4.0: structured template + string[] params/outcomes (both cores share these selectors).
            string[] memory titleOnly = new string[](1);
            templateId = IRealityETHCore(address(rc))
                .createTemplate(
                    Template(
                        AnswerType.Bool,
                        0,
                        false,
                        false,
                        false,
                        false,
                        false,
                        false,
                        address(0),
                        0,
                        titleOnly,
                        _v4NoOutcomes(),
                        "",
                        "",
                        ""
                    )
                );
            assertGt(templateId, 0, "template id should be > 0");
            // The ETH and ERC20 cores no longer share a token-less askQuestion selector: the ERC20 core
            // only exposes askQuestionERC20(args, tokens) (tokens may be 0).
            AskQuestionArgs memory a = AskQuestionArgs(
                templateId,
                _v4Params("Is the sky blue?"),
                _v4NoOutcomes(),
                "",
                "",
                "",
                arbitrator,
                timeout,
                uint32(0),
                0,
                0
            );
            questionId = isERC20
                ? IRealityETHCore_ERC20(address(rc)).askQuestionERC20(a, 0)
                : IRealityETHCore(address(rc)).askQuestion(a);
        } else {
            templateId = rc.createTemplate('{"title": "%s", "type": "bool"}');
            assertGt(templateId, 0, "template id should be > 0");
            questionId = rc.askQuestion(templateId, "Is the sky blue?", arbitrator, timeout, uint32(0), 0);
        }
        assertTrue(questionId != bytes32(0), "question id should be non-zero");

        assertEq(uint256(rc.getTimeout(questionId)), uint256(timeout), "timeout mismatch");
        assertEq(rc.getArbitrator(questionId), arbitrator, "arbitrator mismatch");
        assertFalse(rc.isFinalized(questionId), "fresh question should not be finalized");
    }

    function test_version_configured() public view {
        assertGt(versionNum, 0, "version not configured");
    }
}
