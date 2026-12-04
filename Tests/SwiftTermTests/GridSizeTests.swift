//
//  GridSizeTests.swift
//  SwiftTermTests
//
//  Scape fork (IT-1149 S2.4, F1): `TerminalView.gridSize(for:)` reports the
//  grid a frame holds exactly as `processSizeChange` computes it, and `nil`
//  for a degenerate one; `TerminalView.applyGrid(cols:rows:)` resizes the
//  terminal to a given grid with no frame arithmetic, past `resizeSuspended`,
//  without telling the delegate, without sending anything, and without a soft
//  reset.
//

#if os(macOS)
import AppKit
import Testing
@testable import SwiftTerm

@Suite(.serialized)
@MainActor
struct GridSizeTests {

    private final class RecordingDelegate: TerminalViewDelegate {
        var sizeChanges: [(cols: Int, rows: Int)] = []
        var sent: [[UInt8]] = []

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { sizeChanges.append((newCols, newRows)) }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) { sent.append(Array(data)) }
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private static let fonts: [(name: String, size: CGFloat)] = [("Monaco", 12), ("Menlo", 13), ("Courier", 17)]
    private static let sizes: [CGSize] = [
        CGSize(width: 400, height: 200), CGSize(width: 641, height: 333), CGSize(width: 1280, height: 800),
        CGSize(width: 123, height: 45), CGSize(width: 97.5, height: 61.25),
    ]

    private func makeView(font name: String = "Monaco", size: CGFloat = 12) throws -> TerminalView {
        let font = try #require(NSFont(name: name, size: size))
        return TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 200), font: font)
    }

    private func grid(_ view: TerminalView) -> (cols: Int, rows: Int) {
        view.withTerminal { ($0.cols, $0.rows) }
    }

    @Test func gridSizeIsTheGridProcessSizeChangeProduces() throws {
        for font in Self.fonts {
            for size in Self.sizes {
                let view = try makeView(font: font.name, size: font.size)
                let reported = try #require(view.gridSize(for: size), "\(font.name) \(size) holds a grid")
                view.processSizeChange(newSize: size)
                let applied = grid(view)
                #expect(reported.cols == applied.cols && reported.rows == applied.rows,
                        "\(font.name) \(font.size) at \(size): gridSize \(reported) vs processSizeChange \(applied)")
            }
        }
    }

    @Test func gridSizeResizesNothing() throws {
        let view = try makeView()
        let delegate = RecordingDelegate()
        view.terminalDelegate = delegate
        let before = grid(view)
        _ = view.gridSize(for: CGSize(width: 1280, height: 800))
        #expect(grid(view) == before)
        #expect(delegate.sizeChanges.isEmpty)
    }

    @Test func aDegenerateGridIsNil() throws {
        let view = try makeView()
        #expect(view.gridSize(for: .zero) == nil, "a zero size")
        #expect(view.gridSize(for: CGSize(width: 2, height: 200)) == nil, "under one column")
        #expect(view.gridSize(for: CGSize(width: 400, height: 2)) == nil, "under one row")
        let one = try #require(view.gridSize(for: CGSize(width: 400, height: 200)))
        #expect(one.cols >= 1 && one.rows >= 1)
    }

    @Test func gridSizeNeverTrapsOnASizeThatIsNotAFinitePositiveNumber() throws {
        let view = try makeView()
        let sizes: [CGSize] = [
            CGSize(width: CGFloat.nan, height: 200), CGSize(width: 400, height: CGFloat.nan),
            CGSize(width: CGFloat.infinity, height: 200), CGSize(width: 400, height: -CGFloat.infinity),
            CGSize(width: -400, height: 200), CGSize(width: 400, height: -200), CGSize(width: -1, height: -1),
        ]
        for size in sizes {
            #expect(view.gridSize(for: size) == nil, "\(size)")
        }
    }

    @Test func applyGridIgnoresAGridUnderOneColumnOrOneRow() throws {
        let view = try makeView()
        view.withTerminal { $0.feed(text: "\u{1b}[4h\u{1b}[?1h") }
        view.applyGrid(cols: 33, rows: 11)
        func state() -> [Int] {
            view.withTerminal { [$0.cols, $0.rows, $0.insertMode ? 1 : 0, $0.applicationCursor ? 1 : 0] }
        }
        let before = state()
        #expect(before == [33, 11, 1, 1])
        for (cols, rows) in [(0, 10), (10, 0), (-1, -1)] {
            view.applyGrid(cols: cols, rows: rows)
            #expect(state() == before, "applyGrid(\(cols), \(rows)) is a no-op")
        }
    }

    /// A view whose frames are driven by hand: the tick source starts when the
    /// view asks for a draw.
    private func makeDrivenView() throws -> (TerminalView, ManualTickSource, FrameDriver) {
        let view = try makeView()
        view.frameDriver.invalidate()
        let source = ManualTickSource()
        let driver = FrameDriver(tickSource: source)
        view.frameDriver = driver
        return (view, source, driver)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func applyGridAsksForADrawOnlyForANewGrid() async throws {
        let (view, source, driver) = try makeDrivenView()
        // Whatever the view's setup asked for runs first, and the driver ticks
        // until it is idle and stops: the counts below start from there.
        await drainMainQueue()
        driver.onTick = {}
        func settle() async {
            for _ in 0..<1_000 where source.isRunning {
                source.tick()
                await drainMainQueue()
            }
        }
        await settle()
        #expect(!source.isRunning, "the driver went idle")
        let current = grid(view)
        let baseline = source.startCount

        view.applyGrid(cols: current.cols, rows: current.rows)
        await drainMainQueue()
        #expect(source.startCount == baseline, "an unchanged grid asks for no draw")

        view.applyGrid(cols: current.cols + 7, rows: current.rows + 3)
        await drainMainQueue()
        #expect(source.startCount == baseline + 1, "a new grid asks for one draw")
        driver.shutdown()
    }

    @Test func applyGridResizesToTheGivenGridPastResizeSuspended() throws {
        let view = try makeView()
        view.resizeSuspended = true
        view.processSizeChange(newSize: CGSize(width: 1280, height: 800))
        let suspended = grid(view)
        #expect(suspended.cols != 50 || suspended.rows != 10)

        view.applyGrid(cols: 50, rows: 10)
        #expect(grid(view) == (50, 10))
        #expect(view.resizeSuspended, "applyGrid leaves the flag as it was")
    }

    @Test func applyGridTellsTheDelegateNothingAndSendsNothing() throws {
        let view = try makeView()
        let delegate = RecordingDelegate()
        view.terminalDelegate = delegate
        view.applyGrid(cols: 61, rows: 17)
        view.applyGrid(cols: 61, rows: 17)   // unchanged: only the pixel geometry
        view.applyGrid(cols: 40, rows: 9)
        #expect(grid(view) == (40, 9))
        #expect(delegate.sizeChanges.isEmpty, "no sizeChanged: it would ask the child's owner for the grid again")
        #expect(delegate.sent.isEmpty, "nothing sent")

        // The control: processSizeChange does tell the delegate.
        view.processSizeChange(newSize: CGSize(width: 1280, height: 800))
        #expect(delegate.sizeChanges.count == 1)
    }

    @Test func applyGridKeepsTheModesASoftResetWouldClear() throws {
        let view = try makeView()
        // Insert mode, application cursor keys, a hidden cursor and origin mode: DECSTR clears all four.
        view.withTerminal { $0.feed(text: "\u{1b}[4h\u{1b}[?1h\u{1b}[?25l\u{1b}[?6h") }
        func modes() -> [Bool] {
            view.withTerminal { [$0.insertMode, $0.applicationCursor, $0.cursorHidden, $0.originMode] }
        }
        #expect(modes() == [true, true, true, true])

        view.applyGrid(cols: 72, rows: 20)
        #expect(grid(view) == (72, 20))
        #expect(modes() == [true, true, true, true], "applyGrid does no soft reset")

        // The control: the public resize(cols:rows:) does.
        view.resize(cols: 70, rows: 20)
        #expect(modes() == [false, false, false, false])
    }
}
#endif
