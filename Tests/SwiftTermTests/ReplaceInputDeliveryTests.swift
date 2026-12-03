//
//  ReplaceInputDeliveryTests.swift
//  SwiftTermTests
//
//  Scape fork (IT-1149 S2.4): `LocalProcessTerminalView.replaceInputDelivery`
//  sends user input to a new sink and never to the view's local process, and
//  leaves the input sender's other effects (registering the input with the
//  terminal, keeping the caret in view) as they were.
//

#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import SwiftTerm

@Suite(.serialized)
@MainActor
struct ReplaceInputDeliveryTests {

    private final class Sink: Sendable {
        private let bytes = Locked([UInt8]())
        var received: [UInt8] { bytes.withLock { $0 } }
        func take(_ data: [UInt8]) { bytes.withLock { $0.append(contentsOf: data) } }
    }

    /// A host whose child runs elsewhere: the terminal's own bytes (a paste,
    /// mouse and focus reports) leave through the overridden delegate method.
    private final class PassiveView: LocalProcessTerminalView {
        let terminalBytes = Sink()
        override func send(source: TerminalView, data: ArraySlice<UInt8>) {
            terminalBytes.take(Array(data))
        }
    }

    private func makePassiveView() -> PassiveView {
        let view = PassiveView(
            frame: CGRect(origin: .zero, size: CGSize(width: 400, height: 200)),
            font: nil,
            options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))
        view.frameDriver.invalidate()
        return view
    }

    private func makeView() -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(
            frame: CGRect(origin: .zero, size: CGSize(width: 400, height: 200)),
            font: nil,
            options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))
        view.frameDriver.invalidate()
        return view
    }

    private func keyEvent(_ characters: String, keyCode: Int) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: UInt16(keyCode))!
    }

    /// Starts `/bin/cat` so a write to the process is observable as a send.
    private func startCat(_ view: LocalProcessTerminalView) async throws {
        view.startProcess(executable: "/bin/cat")
        let deadline = Date().addingTimeInterval(10)
        while !view.process.running && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try #require(view.process.running, "cat started")
    }

    /// Waits for the main actor's queued hops (a paste reaches
    /// `send(source:data:)` through one).
    private func drainMain(until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !done() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// (a) Before the swap, input reaches the process (the control: the test
    /// can see a send). After it, keyDown, insertText and send(data:) reach the
    /// sink in order and the process gets nothing more.
    @Test func afterTheSwapKeysAndCommitsReachTheSinkAndNeverTheProcess() async throws {
        let view = makeView()
        try await startCat(view)
        defer { view.terminate() }

        view.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        let sendsBefore = view.process.sendCount
        #expect(sendsBefore == 1, "the control: unswapped input is one send to the process")

        let sink = Sink()
        view.replaceInputDelivery { sink.take($0) }

        view.keyDown(with: keyEvent("a", keyCode: kVK_ANSI_A))
        view.insertText("bc", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.send(data: Array("d".utf8)[...])

        #expect(sink.received == Array("abcd".utf8))
        #expect(view.process.sendCount == sendsBefore, "the process received nothing after the swap")
    }

    /// (a) The whole of a passive host's input: with the delivery swapped and
    /// `send(source:data:)` overridden, keys and commits reach the input sink,
    /// a paste reaches the override, and the running process gets nothing.
    @Test func aPassiveHostGetsKeysCommitsAndPastesAndTheProcessNothing() async throws {
        let view = makePassiveView()
        try await startCat(view)
        defer { view.terminate() }
        let sendsBefore = view.process.sendCount

        let sink = Sink()
        view.replaceInputDelivery { sink.take($0) }

        view.keyDown(with: keyEvent("a", keyCode: kVK_ANSI_A))
        view.insertText("bc", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertText("de", replacementRange: NSRange(location: NSNotFound, length: 0), isPaste: true)
        try await drainMain { !view.terminalBytes.received.isEmpty }

        #expect(sink.received == Array("abc".utf8), "keys and commits: the input sink")
        #expect(view.terminalBytes.received == Array("de".utf8), "the paste: the override")
        #expect(view.process.sendCount == sendsBefore, "the process received nothing")
    }

    /// (a) A view whose process never starts: input reaches the sink, and the
    /// process stays unstarted.
    @Test func anUnstartedViewSendsItsInputToTheSinkAndStartsNothing() {
        let view = makeView()
        let sink = Sink()
        view.replaceInputDelivery { sink.take($0) }

        view.keyDown(with: keyEvent("a", keyCode: kVK_ANSI_A))
        view.insertText("b", replacementRange: NSRange(location: NSNotFound, length: 0))

        #expect(sink.received == Array("ab".utf8))
        #expect(!view.process.running)
        #expect(view.process.sendCount == 0)
    }

    /// (b) Registering the input still runs: a submitted CR flips an armed
    /// OSC 133 prompt to `.submitted`, as it does without the swap.
    @Test func theInputIsStillRegisteredWithTheTerminal() {
        for swapped in [false, true] {
            let view = makeView()
            let sink = Sink()
            if swapped { view.replaceInputDelivery { sink.take($0) } }
            view.feed(text: "\u{1b}]133;A\u{07}>\u{1b}]133;B\u{07}ab")
            #expect(view.withTerminal { $0.buffer.semanticInput } == .armed)

            view.send(data: [0x0d][...])

            #expect(view.withTerminal { $0.buffer.semanticInput } == .submitted,
                    "swapped: \(swapped)")
            if swapped { #expect(sink.received == [0x0d]) }
        }
    }

    /// (b) The UI effect still runs: input scrolls a view the person had
    /// scrolled back to the caret, as it does without the swap.
    @Test func theCaretIsStillBroughtIntoViewOnInput() {
        for swapped in [false, true] {
            let view = makeView()
            let sink = Sink()
            if swapped { view.replaceInputDelivery { sink.take($0) } }
            view.feed(text: String(repeating: "line\r\n", count: 100))
            view.scrollUp(lines: 10)
            #expect(view.withTerminal { $0.displayBuffer.yDisp < $0.displayBuffer.yBase })

            view.send(data: Array("q".utf8)[...])

            #expect(view.withTerminal { $0.displayBuffer.yDisp == $0.displayBuffer.yBase },
                    "swapped: \(swapped)")
        }
    }
}
#endif
