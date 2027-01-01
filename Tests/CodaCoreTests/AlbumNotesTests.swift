import Foundation
import Testing
@testable import CodaCore

@Suite struct AlbumNotesTests {
    @Test func cleanedStripsEditorialHTML() {
        let raw = "Gloomy, glamorous. <i>Lust</i> feels like a postcard.<br>Second line &amp; more."
        #expect(AlbumNotesService.cleaned(raw)
            == "Gloomy, glamorous. Lust feels like a postcard.\nSecond line & more.")
    }

    @Test func cleanedRejectsPlaceholdersAndEmpties() {
        #expect(AlbumNotesService.cleaned(nil) == nil)
        #expect(AlbumNotesService.cleaned("  \n ") == nil)
        #expect(AlbumNotesService.cleaned("暂无简介") == nil)
        #expect(AlbumNotesService.cleaned("No description") == nil)
    }

    @Test func cleanedCollapsesBlankLines() {
        #expect(AlbumNotesService.cleaned("第一段。\n\n\n\n第二段。") == "第一段。\n\n第二段。")
    }
}
