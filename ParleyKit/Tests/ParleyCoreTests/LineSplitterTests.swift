import Foundation
import Testing
@testable import ParleyCore

@Suite struct LineSplitterTests {
    @Test func joinsLinesAcrossChunks() {
        var splitter = LineSplitter()
        #expect(splitter.append(Data("ab".utf8)) == [])
        #expect(splitter.append(Data("c\nde\n\nf".utf8)) == [Data("abc".utf8), Data("de".utf8), Data()])
        #expect(splitter.append(Data("g\n".utf8)) == [Data("fg".utf8)])
        #expect(splitter.append(Data()) == [])
    }

    @Test func handlesALongLineInSmallChunksQuickly() {
        var splitter = LineSplitter()
        let chunk = Data(repeating: 0x41, count: 32_768)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<256 { #expect(splitter.append(chunk).isEmpty) }
        }
        let lines = splitter.append(Data("\n".utf8))
        #expect(lines.count == 1 && lines[0].count == 256 * 32_768)
        // The old approach rescanned the whole buffer per chunk: tens of seconds unoptimised.
        #expect(elapsed < .seconds(5))
    }

    @Test func resetDropsAPartialLine() {
        var splitter = LineSplitter()
        _ = splitter.append(Data("partial".utf8))
        splitter.reset()
        #expect(splitter.append(Data("x\n".utf8)) == [Data("x".utf8)])
    }
}
