import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem
import Testing
@testable import SkydiveMac

private let option = (Int64(kVK_RightOption), UInt64(NX_DEVICERALTKEYMASK | NX_ALTERNATEMASK))
private let command = (Int64(kVK_RightCommand), UInt64(NX_DEVICERCMDKEYMASK | NX_COMMANDMASK))
private let pair = option.1 | command.1
private let leftShift = (Int64(kVK_Shift), UInt64(NX_DEVICELSHIFTKEYMASK | NX_SHIFTMASK))

@Test func changingChatsInterruptsTheVoicePromptButPointingDoesNot() {
    for event in [CGEventType.keyDown, .leftMouseDown, .scrollWheel] {
        var state = GestureState(open: true)
        state.watchingChat = true
        #expect(state.accept(.mouseMoved, key: 0, flags: 0) == nil)
        #expect(state.accept(event, key: 0, flags: 0) == .takeover)
        #expect(!state.watchingChat)
    }
}

@Test func instantStartsOnSecondPhysicalPressAndStopsOnEitherRelease() throws {
    for (first, second) in [(option, command), (command, option)] {
        for (lift, tail) in [(first, second), (second, first)] {
            var state = GestureState(trigger: .instant)
            #expect(state.accept(.flagsChanged, key: first.0, flags: first.1) == nil)
            #expect(state.accept(.flagsChanged, key: first.0, flags: first.1) == nil)
            #expect(!state.needsInput)
            #expect(state.accept(.flagsChanged, key: second.0, flags: pair) == .down)
            #expect(state.needsInput && state.held)
            #expect(state.accept(.flagsChanged, key: second.0, flags: pair) == nil)
            #expect(state.accept(.mouseMoved, key: 0, flags: pair) == nil)
            #expect(state.accept(.flagsChanged, key: lift.0, flags: tail.1) == .up)
            let delivery = try #require(state.pendingRelease)
            #expect(!state.held && state.needsInput)
            #expect(state.accept(.flagsChanged, key: lift.0, flags: tail.1) == nil)
            #expect(state.accept(.flagsChanged, key: tail.0, flags: tail.1) == nil)
            #expect(state.accept(.flagsChanged, key: tail.0, flags: 0) == nil)
            #expect(state.accept(.flagsChanged, key: tail.0, flags: 0) == nil)
            #expect(state.pendingRelease == delivery)
            state.deliveredRelease(delivery)
            #expect(!state.needsInput)
        }
    }
}

@Test func instantRejectsLeftGenericAndUnrelatedFlags() {
    for collision in [
        UInt64(NX_DEVICELALTKEYMASK | NX_ALTERNATEMASK),
        UInt64(NX_DEVICELCMDKEYMASK | NX_COMMANDMASK),
        UInt64(NX_ALPHASHIFTMASK),
        UInt64(NX_SECONDARYFNMASK),
        UInt64(NX_CONTROLMASK),
        leftShift.1
    ] {
        var state = GestureState(trigger: .instant)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair | collision) == nil)
        #expect(!state.needsInput)
        // Releasing the third modifier, or briefly releasing one component, is not a new chord.
        #expect(state.accept(.flagsChanged, key: leftShift.0, flags: pair) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: 0) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .down)
    }
    for (second, flags) in [
        (Int64(kVK_Command), UInt64(NX_DEVICELCMDKEYMASK | NX_COMMANDMASK) | option.1),
        (command.0, UInt64(NX_COMMANDMASK) | option.1),
        (leftShift.0, pair),
    ] {
        var state = GestureState(trigger: .instant)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: second, flags: flags) == nil)
        #expect(!state.needsInput)
    }
}

@Test func instantAbortsOnOtherInputUntilBothComponentsRelease() {
    for type in [CGEventType.keyDown, .keyUp, .scrollWheel, .leftMouseDown, .rightMouseUp,
                 .otherMouseDown, .leftMouseDragged, .flagsChanged] {
        var state = GestureState(trigger: .instant)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .down)
        #expect(state.accept(type, key: leftShift.0, flags: pair | leftShift.1) == .chord)
        #expect(!state.needsInput)
        #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: command.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: 0) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: command.1) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: pair) == .down)
    }
}

@Test func instantProtectsPendingSpeechFromOtherInputBeforeAndAfterReleaseDelivery() throws {
    for type in [CGEventType.keyDown, .keyUp, .mouseMoved, .scrollWheel, .leftMouseDown,
                 .otherMouseUp, .flagsChanged] {
        for delivered in [false, true] {
            var state = GestureState(trigger: .instant)
            _ = state.accept(.flagsChanged, key: option.0, flags: option.1)
            _ = state.accept(.flagsChanged, key: command.0, flags: pair)
            #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == .up)
            if delivered {
                state.working = true
                state.deliveredRelease(try #require(state.pendingRelease))
            }
            #expect(state.accept(.flagsChanged, key: option.0, flags: 0) == nil)
            #expect(state.accept(type, key: leftShift.0, flags: leftShift.1) == .takeover)
            #expect(!state.needsInput && !state.working)
        }
    }

    var state = GestureState(trigger: .instant)
    _ = state.accept(.flagsChanged, key: option.0, flags: option.1)
    _ = state.accept(.flagsChanged, key: command.0, flags: pair)
    #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == .up)
    #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .takeover)
}

@Test func instantIgnoresOldReleaseAcknowledgement() throws {
    var state = GestureState(trigger: .instant)
    for start in [nil, Gesture.takeover] {
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == start)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .down)
        #expect(state.accept(.flagsChanged, key: option.0, flags: command.1) == .up)
        #expect(state.accept(.flagsChanged, key: command.0, flags: 0) == nil)
    }
    let latest = try #require(state.pendingRelease)
    state.deliveredRelease(latest &- 1)
    #expect(state.needsInput)
    state.deliveredRelease(latest)
    #expect(!state.needsInput)
}

@Test func instantResetsOnTriggerChangeAndRealTapLoss() {
    for triggerChange in [false, true] {
        var state = GestureState(trigger: .instant)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        let idleDisable = state.lostInput(.tapDisabledByUserInput, flagsOn: true, inputOn: false)
        #expect(!idleDisable)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .down)
        let revision = state.triggerRevision
        if triggerChange {
            state.trigger = .none
            state.trigger = .instant
        } else {
            let lost = state.lostInput(.tapDisabledByTimeout, flagsOn: false, inputOn: true)
            #expect(lost)
        }
        #expect(!state.held && !state.needsInput && state.triggerRevision != revision)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: 0) == nil)
        #expect(state.accept(.flagsChanged, key: option.0, flags: option.1) == nil)
        #expect(state.accept(.flagsChanged, key: command.0, flags: pair) == .down)
    }
}
