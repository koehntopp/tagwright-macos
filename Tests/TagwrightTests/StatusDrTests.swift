import XCTest
@testable import Tagwright

/// ADR 0121: the album DR is the ALBUM_DR tag and nothing else, and a VERSION whose DR<xx> differs from
/// ALBUM_DR reopens Tags & cover ("Tags incomplete") until the step runs again.
final class StatusDrTests: XCTestCase {
	private func album(_ tags: Tags) -> Album {
		Album(url: URL(fileURLWithPath: "/s"), tracks: [Track(url: URL(fileURLWithPath: "/s/01.flac"), tags: tags, info: StreamInfo())], cover: nil)
	}

	/// A track that is otherwise complete; `version` and `dr` set only what the case is about.
	private func complete(_ version: String?, _ dr: String?) -> Tags {
		var t: Tags = ["ARTIST": ["a"], "ALBUMARTIST": ["A"], "TITLE": ["t"], "ALBUM": ["Al"], "TRACKNUMBER": ["1"], "DISCNUMBER": ["1"],
			"ALBUM_FORMAT": ["CD"], "CATALOGNUMBER": ["X1"], "DATE": ["2010"]]
		if let version { t["VERSION"] = [version] }
		if let dr { t["ALBUM_DR"] = [dr] }
		return t
	}

	func testADifferingVersionDrReopensTheTagsStep() {
		XCTAssertTrue(Album.versionDrOk(complete("2010 DR13 CD", "13")))
		XCTAssertFalse(Album.versionDrOk(complete("2010 DR10 CD", "13")))   // measured 13 since
		XCTAssertFalse(Album.versionDrOk(complete("2010 CD (X1)", "13")))   // ALBUM_DR set, VERSION has no DR
		XCTAssertFalse(Album.versionDrOk(complete("2010 DR13 CD", nil)))    // VERSION has a DR, ALBUM_DR unset
		XCTAssertTrue(Album.versionDrOk(complete("2010 CD (X1)", nil)))     // no DR anywhere is consistent
		XCTAssertTrue(Album.versionDrOk(complete(nil, "13")))               // no VERSION: not judged here
	}

	func testTheTagsStepIsOpenAndNamedTagsIncomplete() {
		let a = album(complete("2010 DR10 CD", "13"))
		XCTAssertEqual(a.missingTracks(.tags).count, 1)
		XCTAssertEqual(a.missing.first { $0.label == "Tags incomplete" }?.count, 1)
		XCTAssertEqual(a.missing.first { $0.label == "Tags incomplete" }?.step, .tags)
		XCTAssertEqual(album(complete("2010 DR13 CD", "13")).missingTracks(.tags).count, 0)
	}

	func testTheAlbumDrIsTheTagAndNeverAMeanOfTheTracks() {
		XCTAssertTrue(album(["DYNAMIC_RANGE": ["11"], "TITLE": ["t"]]).albumDR.isEmpty)
		XCTAssertEqual(album(["DYNAMIC_RANGE": ["11"], "ALBUM_DR": ["12"], "TITLE": ["t"]]).albumDR, "12")
	}
}
