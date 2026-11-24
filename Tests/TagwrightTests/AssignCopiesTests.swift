import XCTest
@testable import Tagwright

/// ADR 0102: one release track on several discs of the album (Phil Collins, Face Value: one Discogs list per group
/// of mixes, a disc per mix in the album).
final class AssignCopiesTests: XCTestCase {
	let titles = ["In The Air Tonight", "This Must Be Love"]
	let mixes = ["2026 Atmos Mix", "2026 Stereo Mix", "Original 1981 Stereo Mix - 2015 Remaster"]

	func album() -> Album {
		var tracks: [Track] = [], n = 0
		for (d, mix) in mixes.enumerated() {
			for t in titles {
				n += 1
				let tags: Tags = ["TITLE": [t], "DISCNUMBER": ["\(d + 1)"], "TRACKNUMBER": ["\(n)"], "SET SUBTITLE": [mix]]
				tracks.append(Track(url: URL(fileURLWithPath: "/fv/Disc \(d + 1)/\(n).flac"), tags: tags, info: StreamInfo()))
			}
		}
		return Album(url: URL(fileURLWithPath: "/fv"), tracks: tracks, cover: nil)
	}

	var release: [DTrack] {
		(0..<4).map { i in DTrack(id: i, disc: 1, number: i + 1, title: titles[i % 2], artist: "Phil Collins", seconds: 0,
			subtitle: i < 2 ? "2026 Atmos Mix - 2026 Stereo Mix" : "Original 1981 Stereo Mix - 2015 Remaster") }
	}

	func testProposalAndNumbering() {
		let a = album(), asg = Assignment(album: a, tracks: release)
		XCTAssertEqual(asg.files.map { [$0.copy, $0.rel ?? -1] }, [[1, 0], [1, 1], [2, 0], [2, 1], [3, 2], [3, 3]])
		XCTAssertEqual(asg.files.map { [$0.ad, $0.at] }, [[1, 1], [1, 2], [2, 1], [2, 2], [3, 1], [3, 2]])
		XCTAssertFalse(asg.dup); XCTAssertEqual(asg.n, 6)
		XCTAssertEqual(asg.runs(a).runs.map(\.disc), [1, 2, 3], "a divider per disc of the album")
	}

	func testTwiceOnOneDiscIsRefused() {
		var asg = Assignment(album: album(), tracks: release)
		asg.files[1].rel = 0
		XCTAssertTrue(asg.dup); XCTAssertEqual(asg.twice, [asg.files[0].key, asg.files[1].key])
	}

	func testWithoutReuseTheReleaseDiscsStay() {
		var asg = Assignment(album: album(), tracks: [
			DTrack(id: 0, disc: 1, number: 1, title: "A", artist: "", seconds: 0, subtitle: ""),
			DTrack(id: 1, disc: 2, number: 1, title: "B", artist: "", seconds: 0, subtitle: ""),
		])
		for k in asg.files.indices { asg.files[k].rel = nil; asg.files[k].copy = 5 }
		asg.files[0].rel = 0; asg.files[1].rel = 1; asg.number()
		XCTAssertEqual([asg.files[0].ad, asg.files[1].ad], [1, 2])
	}

	/// ADR 0108: the dropdown's sections, "Disc N · subtitle"; none for one disc without subtitles.
	func testTrackGroups() {
		let r = release, g = AssignTable.trackGroups(r)
		XCTAssertEqual(g.map(\.count), [2, 2])
		XCTAssertEqual(g.map { AssignTable.groupLabel($0, r) }, ["Disc 1 · 2026 Atmos Mix - 2026 Stereo Mix", "Disc 1 · Original 1981 Stereo Mix - 2015 Remaster"])
		let plain = (0..<3).map { DTrack(id: $0, disc: 1, number: $0 + 1, title: "T\($0)", artist: "", seconds: 0, subtitle: "") }
		XCTAssertNil(AssignTable.groupLabel(plain, plain))
	}

	/// ADR 0109: two mixes on one release disc; the album has a disc per mix in the opposite order. Each disc follows
	/// its own mix (subtitle), and is listed and numbered on its own.
	func testMixesOnOneReleaseDiscFollowTheAlbumDiscs() {
		let rel = ["Raven", "Usher", "Raven", "Usher"].enumerated().map { i, t in
			DTrack(id: i, disc: 1, number: i + 1, title: t, artist: "", seconds: 0, subtitle: i < 2 ? "5.1 Mix" : "Original Stereo Mix")
		}
		var tracks: [Track] = []
		for (d, mix) in [(1, "Original Stereo Mix Of Album"), (2, "DTS 5.1 Surround Mix")] {
			for (n, t) in ["Raven", "Usher"].enumerated() {
				tracks.append(Track(url: URL(fileURLWithPath: "/t/Disc \(d)/\(n).flac"), tags: ["TITLE": [t], "DISCNUMBER": ["\(d)"], "TRACKNUMBER": ["\(n + 1)"], "SET SUBTITLE": [mix]], info: StreamInfo()))
			}
		}
		let a = Assignment(album: Album(url: URL(fileURLWithPath: "/t"), tracks: tracks, cover: nil), tracks: rel)
		XCTAssertEqual(a.files.map { [$0.copy, $0.rel ?? -1] }, [[1, 2], [1, 3], [2, 0], [2, 1]])
		XCTAssertEqual(a.files.map { [$0.ad, $0.at] }, [[1, 1], [1, 2], [2, 1], [2, 2]])
	}

	/// ADR 0109, 0110: the same with a medley in parts per mix; part files take the parts of their own mix, and the
	/// title they get is "Medley (Part)".
	func testMedleyPartsFollowTheirMix() throws {
		let json = """
		{"title":"Tales","artists":[{"name":"A","join":""}],"tracklist":[
		 {"type_":"heading","title":"5.1 Mix"},
		 {"type_":"track","position":"1","title":"Raven","duration":"3:58"},
		 {"type_":"index","position":"","title":"Usher","sub_tracks":[{"position":"2.1","title":"Prelude","duration":"2:00"},{"position":"2.2","title":"Fall","duration":"3:30"}]},
		 {"type_":"heading","title":"Original Stereo Mix"},
		 {"type_":"track","position":"3","title":"Raven","duration":"3:58"},
		 {"type_":"index","position":"","title":"Usher","sub_tracks":[{"position":"4.1","title":"Prelude","duration":"2:00"},{"position":"4.2","title":"Fall","duration":"3:30"}]}]}
		"""
		let rel = Discogs.tracklist(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]))
		XCTAssertEqual(rel.map(\.importTitle), ["Raven", "Usher", "Usher (Prelude)", "Usher (Fall)", "Raven", "Usher", "Usher (Prelude)", "Usher (Fall)"])
		XCTAssertEqual(rel.map(\.number), [1, 2, 2, 2, 3, 4, 4, 4], "parts take their medley's number")
		XCTAssertEqual(rel[1].seconds, 330, "a medley lasts as long as its parts")
		XCTAssertEqual(Discogs.entries(try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])), 4)
		var tracks: [Track] = []
		for (d, mix) in [(1, "Original Stereo Mix Of Album"), (2, "DTS 5.1 Surround Mix")] {
			for (n, t) in ["Raven", "Usher (Prelude)", "Usher (Fall)"].enumerated() {
				tracks.append(Track(url: URL(fileURLWithPath: "/t/Disc \(d)/\(n).flac"), tags: ["TITLE": [t], "DISCNUMBER": ["\(d)"], "TRACKNUMBER": ["\(n + 1)"], "SET SUBTITLE": [mix]], info: StreamInfo()))
			}
		}
		let a = Assignment(album: Album(url: URL(fileURLWithPath: "/t"), tracks: tracks, cover: nil), tracks: rel)
		XCTAssertEqual(a.files.map { [$0.copy, $0.rel ?? -1] }, [[1, 4], [1, 6], [1, 7], [2, 0], [2, 2], [2, 3]])
		XCTAssertEqual(a.files.map { [$0.ad, $0.at] }, [[1, 1], [1, 2], [1, 3], [2, 1], [2, 2], [2, 3]])
	}

	/// ADR 0111: the Sort button orders the rows by their typed or default numbers; skipped rows stay last.
	func testSortByNumbers() {
		var a = Assignment(album: album(), tracks: release)
		a.files[0].t = 9; a.files[5].rel = nil
		a.number(); a.sortByNumbers()
		XCTAssertEqual(a.files.map(\.i), [1, 0, 2, 3, 4, 5], "disc 1 track 9 goes after disc 1 track 2, before disc 2")
	}
}
