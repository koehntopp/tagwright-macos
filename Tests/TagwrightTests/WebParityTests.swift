import XCTest
@testable import Tagwright

/// The web app is the reference (sync layer 3): each test sends cases to scripts/web-oracle.py, which runs the web
/// app's own functions, and compares the native answer. A change of behaviour in the web app fails here until the
/// port follows. Skipped when ../tagwright or its .venv is missing.
final class WebParityTests: XCTestCase {
	static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
	static let python = root.appendingPathComponent("../tagwright/.venv/bin/python").standardized.path

	func web(_ fn: String, _ cases: [Any]) throws -> [Any] {
		guard FileManager.default.isExecutableFile(atPath: Self.python) else { throw XCTSkip("the web app and its .venv are not next to this repo") }
		let p = Process(); p.executableURL = URL(fileURLWithPath: Self.python)
		p.arguments = [Self.root.appendingPathComponent("scripts/web-oracle.py").path]
		let inp = Pipe(), out = Pipe(), err = Pipe()
		p.standardInput = inp; p.standardOutput = out; p.standardError = err
		try p.run()
		inp.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: ["fn": fn, "cases": cases]))
		try inp.fileHandleForWriting.close()
		let data = out.fileHandleForReading.readDataToEndOfFile()
		p.waitUntilExit()
		guard p.terminationStatus == 0 else { throw StepError("web-oracle \(fn): " + String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)) }
		return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [Any])
	}

	static let titles = ["Stay The Night", "We Can Stop The Hurtin'", "Héllo / Wörld?", "AC/DC: Live (2003 Remaster) [Bonus]", "Ça ira — part 2", "日本語のタイトル",
		"Rock'n'Roll Ain't Noise Pollution", "...And Justice for All", "  spaces  ", "Smörgåsbord & Ångström", "Track #1 (feat. Someone)", String(repeating: "Very Long Title ", count: 30), "Ænima", "Öl", "ß"]

	func testNaming() throws {
		let names = Self.titles.enumerated().map { i, t in ["TITLE": [t], "TRACKNUMBER": ["\(i + 1)/\(Self.titles.count)"], "DISCNUMBER": [i % 3 == 0 ? "2" : "1"]] as Tags }
			+ [["TITLE": ["x"], "TRACKNUMBER": ["1"]], ["TITLE": [""], "TRACKNUMBER": ["1"], "DISCNUMBER": ["1"]]]
		for (c, w) in zip(names, try web("bliss_name", names)) { XCTAssertEqual(Naming.blissName(c), w as? String, "bliss_name \(c)") }
		for (c, w) in zip(Self.titles, try web("clean", Self.titles)) { XCTAssertEqual(Naming.clean(c), w as? String, "clean \(c)") }
		let albums: [Tags] = [["ALBUM": ["Chicago 17"], "ALBUMARTIST": ["Chicago"], "VERSION": ["1984 DR13 CD (9 25060-2)"]], ["ALBUM": ["Out Of The Blue"], "ALBUMARTIST": ["Electric Light Orchestra"]],
			["ALBUM": ["Hits 1984 DR13 CD"], "ALBUMARTIST": ["Wham!"], "VERSION": ["1984 DR13 CD"]], ["ALBUM": ["x"]], ["ALBUM": ["Björk's Homogenic"], "ALBUMARTIST": ["Björk"]]]
		for (c, w) in zip(albums, try web("bliss_album", albums)) { XCTAssertEqual(Naming.blissAlbum(c) ?? "", w as? String, "bliss_album \(c)") }
		let versions: [[Any]] = [[1984, "13", "CD", "", "9 25060-2"], [0, "", "Vinyl", "Remastered", "none"], [2007, "8", "SACD", "Limited Edition", ""], [1999, "", "", "", ""]]
		for (c, w) in zip(versions, try web("version_string", versions)) {
			XCTAssertEqual(Naming.versionString(year: "\(c[0])" == "0" ? "" : "\(c[0])", dr: c[1] as! String, format: c[2] as! String, edition: c[3] as! String, catalog: c[4] as! String), w as? String, "version_string \(c)")
		}
	}

	func testLyricKind() throws {
		let cases: [Tags] = [["LYRICS": ["[00:01.00] hi\n[00:02.00] there"]], ["LYRICS": ["just text"]], ["LYRICS": ["[instrumental:true]"]], ["LYRICS": ["[00:00.00] [Instrumental]"]],
			["LYRICS_LANGUAGE": ["zxx"]], [:], ["LYRICS": ["[0:01.00] loose timestamp"]], ["LYRICS": ["  "]], ["LYRICS": ["[00:00.00](Spoken Intro)"]], ["UNSYNCEDLYRICS": ["plain in the other key"]]]
		let name: [LyricsKind: String] = [.lrc: "lrc", .txt: "txt", .instr: "instr", .none: "none"]
		for (c, w) in zip(cases, try web("lyric_kind", cases)) {
			XCTAssertEqual(name[Track(url: URL(fileURLWithPath: "/x.flac"), tags: c, info: StreamInfo()).lyricsKind], w as? String, "lyric_kind \(c)")
		}
	}

	func testAlbumIssues() throws {
		let full: Tags = ["DISCOGS_RELEASE_ID": ["1"], "ALBUMARTIST": ["A"], "CATALOGNUMBER": ["X1"], "ALBUM_FORMAT": ["CD"], "DISCNUMBER": ["1"], "TITLE": ["t"], "ARTIST": ["a"]]
		func with(_ t: Tags, _ k: String, _ v: [String]?) -> Tags { var x = t; x[k] = v; return x }
		let sets: [([Tags], (Int, Int)?, Int)] = [
			([["TITLE": ["a"]], [:]], nil, 1400),
			([with(full, "TRACKNUMBER", ["1"]), with(full, "TRACKNUMBER", ["2"])], (1500, 1500), 1400),
			([with(full, "TRACKNUMBER", ["1"]), with(with(full, "TRACKNUMBER", ["1"]), "ALBUMARTIST", ["B"])], (599, 595), 1400),
			([with(with(full, "TRACKNUMBER", ["1"]), "ALBUM_EDITION", ["Gold"]), with(full, "TRACKNUMBER", ["2"])], nil, 0),
			([with(with(full, "TRACKNUMBER", ["1"]), "CATALOGNUMBER", nil), with(with(with(full, "TRACKNUMBER", ["2"]), "ARTIST", nil), "CATALOGNUMBER", nil)], (1400, 1399), 1400),
			([with(with(full, "TRACKNUMBER", ["3"]), "DISCOGS_RELEASE_ID", nil), with(full, "TRACKNUMBER", ["4"])], (2000, 2000), 1400),
		]
		let cases: [[String: Any]] = sets.map { tags, cov, min in
			["tags": tags, "small_cover": min > 0 && (cov == nil || cov!.0 < min || cov!.1 < min), "cover": cov.map { ["w": $0.0, "h": $0.1] } ?? NSNull(), "min_cover": min]
		}
		let lv: [Issue.Level: String] = [.error: "error", .warn: "warn", .ingest: "ingest", .info: "info"]
		for ((tags, cov, min), w) in zip(sets, try web("album_issues", cases)) {
			var a = Album(url: URL(fileURLWithPath: "/a"), tracks: tags.map { Track(url: URL(fileURLWithPath: "/a/x.flac"), tags: $0, info: StreamInfo()) },
				cover: cov.map { Cover(width: $0.0, height: $0.1, data: Data(), embedded: true) })
			a.minCover = min
			let want = (w as? [[String: String]] ?? []).map { "\($0["level"]!)|\($0["action"]!)|\($0["text"]!)" }
			XCTAssertEqual(a.issues.map { "\(lv[$0.level]!)|\($0.action)|\($0.text)" }, want, "album_issues \(tags)")
		}
	}

	func testLibraryTemplate() throws {
		let base = ["ALBUMARTIST": "Chicago", "ALBUM": "Chicago 17", "VERSION": "1984 DR13 CD (9 25060-2)", "DISCNUMBER": "1", "TRACKNUMBER": "3", "TITLE": "Hard Habit To Break"]
		func with(_ k: String, _ v: String?) -> [String: String] { var x = base; x[k] = v; return x }
		let cases: [([String: String], String)] = [(base, ".flac"), (with("DISCNUMBER", "2/2"), ".mp3"), (with("ALBUMARTIST", nil), ".flac"), (with("TITLE", "???"), ".flac"),
			(with("ALBUM", "Out Of The Blue 1984 DR13 CD (9 25060-2)"), ".flac"), (with("TRACKNUMBER", "12/14"), ".flac"), (with("TITLE", "Ça ira / Ångström"), ".flac")]
		let w = try web("template_target", cases.map { ["tags": $0.0, "suffix": $0.1] })
		for ((tags, suffix), want) in zip(cases, w) {
			let want = want as? [String: Any] ?? [:]
			do {
				let t = try LibTemplate.target(LibTemplate.default, tags, suffix: suffix)
				XCTAssertEqual(t.albumDir, want["album_dir"] as? [String], "album_dir \(tags)")
				XCTAssertEqual(t.discDir, want["disc_dir"] as? String, "disc_dir \(tags)")
				XCTAssertEqual(t.filename, want["filename"] as? String, "filename \(tags)")
			} catch is LibTemplate.MissingTag { XCTAssertEqual(want["error"] as? String, "MissingTag", "\(tags)")
			} catch { XCTAssertEqual(want["error"] as? String, "ValueError", "\(tags): \(error)") }
		}
	}

	func testLyricsDecisions() async throws {
		let lrc = "[00:01.00] i don't want you\n[00:05.00] to misunderstand me"
		let found: [String: Any] = ["syncedLyrics": lrc, "plainLyrics": "i don't want you\nto misunderstand me", "duration": 200, "instrumental": false]
		let base: Tags = ["ALBUMARTIST": ["Chicago"], "TITLE": ["Stay The Night"], "ALBUM": ["Chicago 17"]]
		func with(_ k: String, _ v: [String]?) -> Tags { var x = base; x[k] = v; return x }
		// The third element is the ADR 0120 search answer: a list of records, NSNull for "no answer", nil for no
		// search at all. The file is 200 s long, so a record within 3 s of that is the same recording.
		let cases: [(Tags, [Any], Any?)] = [
			(base, [found], nil),
			(base, [["plainLyrics": "plain only", "duration": 200]], nil),
			(base, [[String: Any](), [String: Any](), [String: Any](), [String: Any]()], nil),
			(base, [NSNull()], nil),
			(base, [["instrumental": true, "duration": 200]], nil),
			(with("TITLE", ["Stay The Night (Remastered)"]), [[String: Any](), [String: Any](), found], nil),
			(with("ALBUMARTIST", ["Various Artists"]).merging(["ARTIST": ["Chicago"]]) { $1 }, [[String: Any](), [String: Any](), found], nil),
			(with("LYRICS", ["[00:01.00] already synced"]), [], nil),
			(with("LYRICS", ["plain text already"]), [found], nil),
			(with("LYRICS_LANGUAGE", ["zxx"]), [], nil),
			(with("ALBUMARTIST", nil), [found], nil),
			// ADR 0120: the exact lookup has no usable synced lyrics, so the search is asked once
			(base, [["plainLyrics": "words"]], [["albumName": "Other", "duration": 199.0, "syncedLyrics": lrc, "plainLyrics": "x"], ["albumName": "Chicago 17", "duration": 202.0, "syncedLyrics": "[00:09.000]mine"]]),
			(base, [[String: Any]()], [["albumName": "X", "duration": 200.0, "syncedLyrics": lrc]]),
			(base, [["plainLyrics": "words"]], [["albumName": "Chicago 17", "duration": 400.0, "syncedLyrics": lrc]]),
			(base, [["plainLyrics": "words"]], NSNull()),
			(base, [["instrumental": true, "duration": 200, "syncedLyrics": lrc]], [["albumName": "Chicago 17", "duration": 200.0, "syncedLyrics": lrc]]),
		]
		let w = try web(
			"lyrics_fetch",
			cases.map { c -> [String: Any] in
				var d: [String: Any] = ["tags": c.0, "length": 200.0, "answers": c.1]
				if let s = c.2 { d["search"] = s }
				return d
			}
		)
		for ((tags, answers, searchAnswer), want) in zip(cases, w) {
			let want = want as? [String: Any] ?? [:]
			var left = answers, calls = 0, asked = 0
			let search: (([String: String]) async -> Lrc.Search)? = searchAnswer == nil ? nil : { _ in
				asked += 1
				guard let s = searchAnswer, !(s is NSNull) else { return .failed }
				return .found((s as? [[String: Any]]) ?? [])
			}
			let r = await Lrc.decide(
				tags: tags,
				length: 200,
				log: { _ in },
				lookup: { _ in
					calls += 1
					guard !left.isEmpty else { return .notFound }
					let a = left.removeFirst()
					if a is NSNull { return .failed }
					let d = a as? [String: Any] ?? [:]
					return d.isEmpty ? .notFound : .found(d)
				},
				search: search
			)
			XCTAssertEqual(r.action, want["action"] as? String, "action \(tags)")
			XCTAssertEqual(r.kind, want["kind"] as? String, "kind \(tags)")
			XCTAssertEqual(r.lyrics, want["lyrics"] as? String, "lyrics \(tags)")
			XCTAssertEqual(calls, want["calls"] as? Int, "lookups \(tags)")
			XCTAssertEqual(asked, (want["search_calls"] as? [Any])?.count ?? 0, "searches \(tags)")
		}
	}

	/// ADR 0121: VERSION carries the album DR; it is current when its DR<xx> equals ALBUM_DR.
	func testVersionDr() throws {
		func tags(_ version: String?, _ dr: String?) -> Tags {
			var t: Tags = [:]
			if let version { t["VERSION"] = [version] }
			if let dr { t["ALBUM_DR"] = [dr] }
			return t
		}
		let cases = [tags("2010 DR13 CD", "13"), tags("2010 DR10 CD", "13"), tags("2010 CD (TST-001)", "13"), tags("2010 DR13 CD", nil),
			tags("2010 CD (TST-001)", nil), tags(nil, "13"), tags("DR12 CD", nil), tags("Hits 1984 DR13 CD", "13"), tags("2010 DR120 CD", "120")]
		for (c, w) in zip(cases, try web("version_dr_ok", cases)) {
			XCTAssertEqual(Album.versionDrOk(c), w as? Bool, "version_dr_ok \(c)")
		}
	}

	func testReleaseTags() throws {
		for id in ["9886890", "1524544"] {
			let json = Self.root.appendingPathComponent("Tests/TagwrightTests/Fixtures/discogs/\(id).json")
			let r = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
			let w = try XCTUnwrap(try web("release_tags", [json.path]).first as? [String: [String: [String]]])
			XCTAssertEqual(Discogs.discogsTags(r), w["discogs"], "DISCOGS_* of \(id)")
			XCTAssertEqual(Discogs.playerTags(r), w["player"], "player tags of \(id)")
		}
	}

	/// ADR 0100: ARTIST and the credits of every track, one value per name, track ranges respected.
	func testTrackCredits() throws {
		for id in ["9886890", "1524544"] {
			let json = Self.root.appendingPathComponent("Tests/TagwrightTests/Fixtures/discogs/\(id).json")
			let r = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
			let w = try XCTUnwrap(try web("track_tags", [json.path]).first as? [[String: [String]]])
			var flat: [([String: Any], [String: Any]?)] = []
			for t in r["tracklist"] as? [[String: Any]] ?? [] {
				let parts = t["type_"] as? String == "index" ? t["sub_tracks"] as? [[String: Any]] ?? [] : []
				if !parts.isEmpty || t["type_"] as? String == "track" { flat.append((t, nil)) }
				flat += parts.map { ($0, t) }
			}
			XCTAssertEqual(flat.count, w.count, "tracks of \(id)")
			for (i, (e, p)) in flat.enumerated() { XCTAssertEqual(Credits.trackTags(r, entry: e, parent: p), w[i], "track \(i) of \(id)") }
			XCTAssertEqual(Discogs.tracklist(r).map(\.credits), w, "the tracklist's tracks are flat_tracks, parts included (ADR 0109) of \(id)")
		}
	}

	/// ADR 0101: disc and track from positions with media labels, headings, vinyl sides.
	func testPositions() throws {
		let cases: [[String]] = [
			["1-1", "2.3", "CD2-4", "DVD1-1", "SACD1-4", "BD2-1", "HDCD1-3", "CD1"],
			["SACD-1", "SACD-2", "CD-1", "DVD-1", "CD-2"],
			["CD1-1", "CD2-1", "DVD-1", "BD3"],
			["#Disc 1 (SA-CD): Piano Man", "SACD-1", "#Disc 2 (CD): Rare", "CD-1", "#Disc 3 (DVD)", "DVD-11"],
			["#Disc 1", "CD-1", "#Disc 2", "CD-1"],
			["#SACD 1", "1", "2", "#Blu-ray 2", "1", "#Bonus", "3"],
			["A1", "B2", "1", "", "A1.1", "AA1"],
		]
		let w = try web("positions", cases)
		for (c, want) in zip(cases, w) {
			var p = Positions(), got: [[Int]] = []
			for item in c {
				if item.hasPrefix("#") { p.heading(String(item.dropFirst())) } else { got.append(p.place(item).map { [$0.0, $0.1] } ?? []) }
			}
			XCTAssertEqual(got, want as? [[Int]], "\(c)")
		}
	}

	/// ADR 0101: the SACD + CD + DVD set of Billy Joel, Piano Man (2024) gets three discs.
	func testTracklistMediaLabels() throws {
		let r: [String: Any] = ["tracklist": [
			["type_": "heading", "title": "Disc 1 (SA-CD): Piano Man"], ["type_": "track", "position": "SACD-1", "title": "A"],
			["type_": "track", "position": "SACD-2", "title": "B"], ["type_": "heading", "title": "Disc 2 (CD): Rare"],
			["type_": "track", "position": "CD-1", "title": "C"], ["type_": "track", "position": "DVD-1", "title": "D"],
		]]
		XCTAssertEqual(Discogs.tracklist(r).map { [$0.disc, $0.number] }, [[1, 1], [1, 2], [2, 1], [2, 1]])
	}
}
