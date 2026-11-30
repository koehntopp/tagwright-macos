import XCTest
@testable import Tagwright

/// ADR 0116: "No sort artist" and "Sort artist differs" are optional items, opened in the tag editor (no step).
final class SortItemsTests: XCTestCase {
	private func album(_ tags: [Tags]) -> Album {
		Album(url: URL(fileURLWithPath: "/s"), tracks: tags.enumerated().map { Track(url: URL(fileURLWithPath: "/s/\($0.offset).flac"), tags: $0.element, info: StreamInfo()) }, cover: nil)
	}

	func testNoSortArtistNeedsADiscogsRelease() {
		XCTAssertTrue(album([["TITLE": ["a"]]]).sortItems.isEmpty)
		let items = album([["TITLE": ["a"], "DISCOGS_RELEASE_ID": ["1"]], ["TITLE": ["b"], "DISCOGS_RELEASE_ID": ["1"], "ALBUMARTISTSORT": ["X"]]]).sortItems
		XCTAssertEqual(items.map(\.label), ["No sort artist"])
		XCTAssertEqual(items[0].count, 1)
		XCTAssertNil(items[0].step)
		XCTAssertTrue(items[0].optional)
	}

	func testSortArtistDiffersFromTheKnownName() {
		let id = "11111111-2222-3333-4444-555555555555"
		SortNames.remember(id, "Straits, Dire", save: false)
		let base: Tags = ["DISCOGS_RELEASE_ID": ["1"], "MUSICBRAINZ_ALBUMID": [id], "LYRICS": ["[00:01.00]la la"]]
		var t = base; t["ALBUMARTISTSORT"] = ["Dire Straits"]
		let a = album([t, t])
		XCTAssertTrue(a.sortDiffers)
		XCTAssertEqual(a.sortItems.map(\.label), ["Sort artist differs"])
		XCTAssertEqual(a.sortItems[0].note, "MusicBrainz: Straits, Dire")
		XCTAssertFalse(a.fileOptional)   // checked live, not cached with the files
		t["ALBUMARTISTSORT"] = ["Straits, Dire"]
		XCTAssertTrue(album([t]).sortItems.isEmpty)
		XCTAssertFalse(album([base]).sortDiffers)   // nothing set: "No sort artist" instead
	}
}
