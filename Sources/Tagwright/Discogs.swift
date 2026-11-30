import Foundation
import CryptoKit
import Security

/// Secrets live in the Keychain only (ADR 0007).
enum Keychain {
	static func get(_ account: String) -> String? {
		let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Tagwright", kSecAttrAccount as String: account, kSecReturnData as String: true]
		var r: AnyObject?
		guard SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess, let d = r as? Data else { return nil }
		return String(data: d, encoding: .utf8)
	}
	static func set(_ account: String, _ value: String) {
		let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Tagwright", kSecAttrAccount as String: account]
		SecItemDelete(base as CFDictionary)
		guard !value.isEmpty else { return }
		SecItemAdd(base.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil)
	}
}


// MARK: rate limiter (ADR 0053): one request at a time, >= 1.1 s apart, 5 s extra when the quota is nearly used up

actor RateLimiter {
	private var last = Date.distantPast
	private var extra: TimeInterval = 0
	let interval: TimeInterval
	init(interval: TimeInterval) { self.interval = interval }

	func wait() async {
		let due = last.addingTimeInterval(interval + extra)
		let delay = due.timeIntervalSinceNow
		if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
		last = Date(); extra = 0
	}
	func slowDown(_ s: TimeInterval) { extra = s }
}

struct DiscogsHit: Identifiable, Hashable {
	var id: Int
	var title: String, year: String, format: String, label: String, catno: String, country = "", thumb = ""
	var tracks: Int?          // filled in after the list appears
	var match = ""            // "MusicBrainz"
}

struct DTrack: Identifiable, Hashable {
	var id: Int
	var disc: Int, number: Int, title: String, artist: String, seconds: Int, subtitle: String
	var credits = Tags()   // ARTIST and the credit tags, one value per name (ADR 0100)
	var position = ""   // the Discogs position as written ("A1", "2-3"), TRACK_NUMBER_TEXT
	var partOf = ""   // the medley this is a part of (ADR 0060, 0109)
	/// The title the track gives a file: a part of a medley as "Medley (Part)" (ADR 0110).
	var importTitle: String { partOf.isEmpty ? title : "\(partOf) (\(title))" }
}

enum Discogs {
	static let limiter = RateLimiter(interval: 1.1)
	nonisolated(unsafe) static var cache: [String: [String: Any]] = [:]

	static func get(_ path: String, _ q: [String: String] = [:]) async throws -> [String: Any] {
		let key = path + (q.isEmpty ? "" : "?" + q.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&"))
		if let c = cache[key] { return c }
		guard let token = Keychain.get("discogs"), !token.isEmpty else { throw StepError("Enter your Discogs token in Settings") }
		var c = URLComponents(string: "https://api.discogs.com/\(path)")!
		if !q.isEmpty { c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) } }
		var r = URLRequest(url: c.url!)
		r.setValue("Tagwright/1.0", forHTTPHeaderField: "User-Agent")
		r.setValue("Discogs token=\(token)", forHTTPHeaderField: "Authorization")
		for attempt in 0..<4 {
			await limiter.wait()
			let (d, resp) = try await URLSession.shared.data(for: r)
			let http = resp as? HTTPURLResponse
			if let rem = http?.value(forHTTPHeaderField: "X-Discogs-Ratelimit-Remaining").flatMap(Int.init), rem < 3 { await limiter.slowDown(5) }
			switch http?.statusCode ?? 0 {
			case 200:
				let j = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
				cache[key] = j
				return j
			case 429 where attempt < 3: try await Task.sleep(for: .seconds(60)); continue
			case 429: throw StepError("Discogs rate limit reached; try again in a minute")
			case 401: throw StepError("Discogs refused the token (401); check it in Settings")
			case 404: throw StepError("Discogs: not found")
			case let s: throw StepError("Discogs answered \(s)")
			}
		}
		throw StepError("Discogs did not answer")
	}

	/// A numeric query loads that release directly (ADR 0053).
	static func search(query: String) async throws -> [DiscogsHit] {
		let q = query.trimmingCharacters(in: .whitespaces)
		if let id = Int(q) {
			let r = try await get("releases/\(id)")
			return [hit(r, id: id)]
		}
		let j = try await get("database/search", ["type": "release", "q": q, "per_page": "20"])
		return (j["results"] as? [[String: Any]] ?? []).compactMap { r in
			guard let id = r["id"] as? Int else { return nil }
			return DiscogsHit(id: id, title: r["title"] as? String ?? "", year: r["year"] as? String ?? "", format: (r["format"] as? [String])?.joined(separator: ", ") ?? "",
				label: (r["label"] as? [String])?.prefix(2).joined(separator: ", ") ?? "", catno: r["catno"] as? String ?? "",
				country: r["country"] as? String ?? "", thumb: r["thumb"] as? String ?? "")
		}
	}

	private static func hit(_ r: [String: Any], id: Int) -> DiscogsHit {
		let artists = artistNames(r["artists"] as? [[String: Any]] ?? [])
		let labels = r["labels"] as? [[String: Any]] ?? []
		let fmt = (r["formats"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ") ?? ""
		return DiscogsHit(id: id, title: "\(artists) - \(r["title"] as? String ?? "")", year: (r["year"] as? Int).map(String.init) ?? "", format: fmt,
			label: labels.first?["name"] as? String ?? "", catno: labels.first?["catno"] as? String ?? "", country: r["country"] as? String ?? "",
			thumb: (r["thumb"] as? String) ?? ((r["images"] as? [[String: Any]])?.first?["uri150"] as? String ?? ""), tracks: entries(r))
	}

	/// The release's tracks, medley parts not counted.
	static func entries(_ r: [String: Any]) -> Int { tracklist(r).filter(\.partOf.isEmpty).count }

	static func trackCount(_ id: Int) async -> Int? { (try? await get("releases/\(id)")).map(entries) }

	// MARK: names (fixtags.clean_name, artist_names)

	static func name(_ s: String) -> String { s.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }

	static func artistNames(_ artists: [[String: Any]]) -> String {
		var out = ""
		for a in artists {
			out += name(a["name"] as? String ?? "")
			let j = (a["join"] as? String ?? "").trimmingCharacters(in: .whitespaces)
			if !j.isEmpty { out += j == "," ? ", " : " \(j) " }
		}
		return out.trimmingCharacters(in: .whitespaces)
	}

	// MARK: tracklist (ADR 0053, 0060, 0081)

	static func tracklist(_ r: [String: Any]) -> [DTrack] {
		var out: [DTrack] = []
		var heading = "", positions = Positions()
		let albumArtist = artistNames(r["artists"] as? [[String: Any]] ?? [])
		let order = Credits.order(r)
		for t in r["tracklist"] as? [[String: Any]] ?? [] {
			let type = t["type_"] as? String ?? "track"
			let title = (t["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
			if type == "heading" {
				heading = title
				positions.heading(title)
				continue
			}
			var pos = t["position"] as? String ?? ""
			let parts = type == "index" ? t["sub_tracks"] as? [[String: Any]] ?? [] : []
			if let f = parts.first {
				pos = (f["position"] as? String ?? "").replacingOccurrences(of: #"\.\d+$"#, with: "", options: .regularExpression)
			} else if type != "track" { continue }
			let seen = out.filter(\.partOf.isEmpty)   // parts take their medley's number
			var disc = 1, no = seen.count + 1
			if let (d, n) = positions.place(pos) { disc = d; no = n }
			else if let last = seen.last, positions.head == 0 { disc = last.disc; no = (seen.filter { $0.disc == disc }.count) + 1 }
			let ta = artistNames(t["artists"] as? [[String: Any]] ?? [])
			func secs(_ e: [String: Any]) -> Int {
				let p = (e["duration"] as? String ?? "").split(separator: ":").compactMap { Int($0) }
				return p.count == 2 ? p[0] * 60 + p[1] : p.count == 3 ? p[0] * 3600 + p[1] * 60 + p[2] : 0
			}
			let isDisc = heading.range(of: "^" + Positions.discHeading, options: [.regularExpression, .caseInsensitive]) != nil
			let whole = parts.isEmpty ? secs(t) : parts.map(secs).reduce(0, +)
			var tr = DTrack(id: out.count, disc: disc, number: no, title: title, artist: ta.isEmpty ? albumArtist : ta, seconds: whole, subtitle: isDisc ? "" : heading)
			tr.position = pos
			tr.credits = Credits.trackTags(r, entry: t, order: order)
			out.append(tr)
			// a medley or a work in parts: the entry is one release track (one file), its parts are tracks of their
			// own for files split by part, on the entry's disc and number (ADR 0060, 0109); ids follow flat_tracks
			for p in parts {
				let pa = artistNames(p["artists"] as? [[String: Any]] ?? [])
				var pt = DTrack(id: out.count, disc: disc, number: no, title: (p["title"] as? String ?? "").trimmingCharacters(in: .whitespaces), artist: pa.isEmpty ? tr.artist : pa, seconds: secs(p), subtitle: tr.subtitle)
				pt.position = p["position"] as? String ?? ""
				pt.partOf = title
				pt.credits = Credits.trackTags(r, entry: p, parent: t, order: order)
				out.append(pt)
			}
		}
		return out
	}

	// MARK: the tags a release gives (fixtags.discogs_extra_tags, ADR 0053 table)

	static func tagKey(_ prefix: String, _ text: String) -> String {
		let slug = text.uppercased().replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
		return slug.isEmpty ? "" : prefix + slug
	}

	static func extraTags(_ r: [String: Any]) -> Tags {
		var tags = Tags()
		var order: [String] = []
		func add(_ key: String, _ value: String) {
			let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
			guard !key.isEmpty, !v.isEmpty, !(tags[key]?.contains(v) ?? false) else { return }
			tags[key, default: []].append(v); order.append(key)
		}
		for c in r["companies"] as? [[String: Any]] ?? [] { add(tagKey("ALBUM_COMPANY_", c["entity_type_name"] as? String ?? ""), name(c["name"] as? String ?? "")) }
		for a in r["extraartists"] as? [[String: Any]] ?? [] {
			let role = a["role"] as? String ?? ""
			let detail = role.range(of: #"\[(.*)\]"#, options: .regularExpression).map { String(role[$0]).dropFirst().dropLast() }
			let base = role.replacingOccurrences(of: #"\s*\[.*?\]"#, with: "", options: .regularExpression)
			let n = name(a["name"] as? String ?? "")
			let value = (detail != nil && !n.isEmpty) ? "\(n) [\(detail!)]" : n
			for rr in base.split(separator: ",") { add(tagKey("ALBUM_CREDIT_", String(rr)), value) }
		}
		for i in r["identifiers"] as? [[String: Any]] ?? [] {
			let desc = (i["description"] as? String ?? "").trimmingCharacters(in: .whitespaces), val = (i["value"] as? String ?? "").trimmingCharacters(in: .whitespaces)
			add(tagKey("ALBUM_IDENT_", i["type"] as? String ?? ""), (!desc.isEmpty && !val.isEmpty) ? "\(val) (\(desc))" : val)
		}
		for l in r["labels"] as? [[String: Any]] ?? [] {
			add("ALBUM_RELEASE_LABELS", name(l["name"] as? String ?? ""))
			let cat = (l["catno"] as? String ?? "").trimmingCharacters(in: .whitespaces)
			if cat.lowercased() != "none" { add("ALBUM_RELEASE_CATALOGNUMBERS", cat) }
		}
		for f in r["formats"] as? [[String: Any]] ?? [] {
			add("ALBUM_RELEASE_FORMAT", f["name"] as? String ?? "")
			for d in f["descriptions"] as? [String] ?? [] { add("ALBUM_RELEASE_FORMAT_DESCRIPTIONS", d) }
			add("ALBUM_RELEASE_FORMAT_TEXT", f["text"] as? String ?? "")
		}
		for g in r["genres"] as? [String] ?? [] { add("ALBUM_RELEASE_GENRES", g) }
		for s in r["styles"] as? [String] ?? [] { add("ALBUM_RELEASE_STYLES", s) }
		for s in r["series"] as? [[String: Any]] ?? [] { add("ALBUM_RELEASE_SERIES", s["name"] as? String ?? "") }
		add("ALBUM_RELEASE_NOTES", r["notes"] as? String ?? "")
		add("ALBUM_RELEASE_DATE_FULL", r["released"] as? String ?? "")
		add("ALBUM_RELEASE_DATA_QUALITY", r["data_quality"] as? String ?? "")
		return tags
	}

	/// Player tags filled from a release when empty (ADR 0053 table); catalogue number and format are led by Discogs (ADR 0080).
	static func uniq(_ xs: [String]) -> [String] { var seen = Set<String>(); return xs.filter { !$0.isEmpty && seen.insert($0).inserted } }

	/// The Discogs-owned DISCOGS_* tags of a release (app.py release_tags): replaced on every assignment.
	static func discogsTags(_ r: [String: Any]) -> Tags {
		let artists = r["artists"] as? [[String: Any]] ?? [], labels = r["labels"] as? [[String: Any]] ?? []
		let rid = (r["id"] as? Int).map(String.init) ?? "\(r["id"] ?? "")"
		let artistURLs = artists.compactMap { ($0["id"] as? Int).map { "https://www.discogs.com/artist/\($0)" } }
		let master = (r["master_id"] as? Int).flatMap { $0 > 0 ? $0 : nil }
		var t: Tags = [
			"DISCOGS_RELEASE_URL": [r["uri"] as? String ?? ""],
			"DISCOGS_MASTER_ID": master.map { ["m\($0)"] } ?? [],
			"DISCOGS_MASTER_URL": master.map { ["https://www.discogs.com/master/\($0)"] } ?? [],
			"DISCOGS_ARTIST_URL": artistURLs, "DISCOGS_ALBUMARTIST_URL": artistURLs,
			"DISCOGS_ARTIST_LIST": [artists.map { name($0["name"] as? String ?? "") }.joined(separator: ", ")],
			"DISCOGS_LABEL_URL": labels.compactMap { ($0["id"] as? Int).map { "https://www.discogs.com/label/\($0)" } },
			"DISCOGS_ARTWORK_URL": ["https://www.discogs.com/viewimages?release=\(rid)"],
			"DISCOGS_CATALOG_NUMBER": uniq(labels.compactMap { l in (l["catno"] as? String).flatMap { $0.isEmpty ? nil : "\(name(l["name"] as? String ?? "")): \($0)" } }),
			"DISCOGS_ALBUM_RELEASECOUNTRY": [r["country"] as? String ?? ""],
			"DISCOGS_RELEASE_NOTES": [(r["notes"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)],
			"DISCOGS_VIDEO_URL": uniq((r["videos"] as? [[String: Any]] ?? []).compactMap { v in (v["uri"] as? String).map { "\((v["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)): \($0)" } }),
		]
		var roles: [(String, [String])] = []   // Recorded At, Mixed At, Pressed By, ...: one joined tag per role
		for c in r["companies"] as? [[String: Any]] ?? [] {
			let role = (c["entity_type_name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
			guard !role.isEmpty, !["copyright (c)", "phonographic copyright (p)"].contains(role.lowercased()) else { continue }
			let key = tagKey("DISCOGS_", role), n = name(c["name"] as? String ?? "")
			guard !key.isEmpty else { continue }
			if let i = roles.firstIndex(where: { $0.0 == key }) { if !n.isEmpty, !roles[i].1.contains(n) { roles[i].1.append(n) } } else { roles.append((key, n.isEmpty ? [] : [n])) }
		}
		for (k, v) in roles where t[k] == nil { t[k] = v.isEmpty ? [] : [v.joined(separator: ", ")] }
		return t.mapValues { $0.filter { !$0.isEmpty } }.filter { !$0.value.isEmpty }
	}

	static func playerTags(_ r: [String: Any]) -> Tags {
		var t = Tags()
		func set(_ k: String, _ v: [String]) { let x = v.filter { !$0.isEmpty }; if !x.isEmpty { t[k] = x } }
		set("GENRE", uniq(r["genres"] as? [String] ?? []))
		set("MOOD", [(r["styles"] as? [String] ?? []).joined(separator: ", ")])
		let labels = r["labels"] as? [[String: Any]] ?? []
		set("LABEL", uniq(labels.map { name($0["name"] as? String ?? "") }))
		set("MEDIA", [(r["formats"] as? [[String: Any]] ?? []).filter { !($0["name"] as? String ?? "").isEmpty }.map { f -> String in
			let d = (f["descriptions"] as? [String] ?? []).joined(separator: ",")
			return (f["name"] as? String ?? "") + (d.isEmpty ? "" : " (\(d))")
		}.joined(separator: ", ")])
		set("COUNTRY", [r["country"] as? String ?? ""])
		set("BARCODE", [((r["identifiers"] as? [[String: Any]] ?? []).first { ($0["type"] as? String) == "Barcode" })?["value"] as? String ?? ""])
		set("CATALOG", uniq(labels.compactMap { ($0["catno"] as? String)?.trimmingCharacters(in: .whitespaces) }.filter { $0.lowercased() != "none" }))
		let companies = r["companies"] as? [[String: Any]] ?? []
		func company(_ type: String) -> [String] { uniq(companies.filter { ($0["entity_type_name"] as? String ?? "").lowercased() == type }.map { name($0["name"] as? String ?? "") }) }
		set("COPYRIGHT", [(company("phonographic copyright (p)").map { "℗ \($0)" } + company("copyright (c)").map { "© \($0)" }).joined(separator: ", ")])
		set("PUBLISHER", [company("published by").joined(separator: ", ")])
		// the credits (COMPOSER ... PERSONNEL) are per track: Credits.trackTags (ADR 0100)
		return t
	}

	// MARK: master (fixtags.fetch_master, master_year)

	static func master(of r: [String: Any]) async -> (title: String, year: Int?) {
		let title = (r["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
		guard let mid = r["master_id"] as? Int, mid > 0, let m = try? await get("masters/\(mid)") else { return (title, nil) }
		var year: Int?
		if let main = m["main_release"] as? Int, let mr = try? await get("releases/\(main)") { year = mr["year"] as? Int }
		return ((m["title"] as? String ?? title).trimmingCharacters(in: .whitespaces), year)
	}

	static func release(_ id: Int) async throws -> [String: Any] { try await get("releases/\(id)") }

	static func imageData(_ r: [String: Any]) async -> Data? {
		let imgs = r["images"] as? [[String: Any]] ?? []
		guard let u = (imgs.first { ($0["type"] as? String) == "primary" } ?? imgs.first)?["uri"] as? String, let url = URL(string: u), let token = Keychain.get("discogs") else { return nil }
		var q = URLRequest(url: url); q.setValue("Tagwright/1.0", forHTTPHeaderField: "User-Agent"); q.setValue("Discogs token=\(token)", forHTTPHeaderField: "Authorization")
		await limiter.wait()
		return try? await URLSession.shared.data(for: q).0
	}
}

// MARK: MusicBrainz (ADR 0023)

struct MBHit: Identifiable, Hashable {
	var id: String
	var title: String, artist: String, date: String, country: String, tracks: Int, catno: String, label: String, format: String, barcode: String
	var match = ""
	var thumbOK = true
}

/// Known sort names of MusicBrainz releases (ADR 0116, app.py mb_sorts): release ID -> sort artist, "" for a
/// release MusicBrainz does not know. Kept in Application Support as mb-sort-names.json, updated by every lookup.
enum SortNames {
	static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Tagwright/mb-sort-names.json")
	private static let lock = NSLock()
	nonisolated(unsafe) private static var known: [String: String] = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]

	static func name(_ id: String) -> String? { lock.lock(); defer { lock.unlock() }; return known[id.lowercased()] }

	static func remember(_ id: String, _ sort: String, save: Bool = true) {   // save: false in tests
		lock.lock()
		guard known[id.lowercased()] != sort else { lock.unlock(); return }
		known[id.lowercased()] = sort
		let d = save ? try? JSONEncoder().encode(known) : nil
		lock.unlock()
		guard let d else { return }
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		try? d.write(to: url, options: .atomic)
		Task { @MainActor in NotificationCenter.default.post(name: changed, object: nil) }
	}
	static let changed = Notification.Name("SortNamesChanged")
}

struct MBRelease {
	var id: String, year: String, tracks: Int, discogsIDs: [Int], group: String
}

enum MusicBrainz {
	static let limiter = RateLimiter(interval: 1.1)
	nonisolated(unsafe) static var cache: [String: Any] = [:]
	static let diskCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Tagwright/musicbrainz")

	/// The release's artist credit with each artist's sort name and the join phrases (app.py mb_sort_names, ADR 0112);
	/// the light lookup of ADR 0117. Empty when MusicBrainz does not know the release. Remembered in SortNames (ADR 0116).
	static func sortName(_ id: String) async throws -> String {
		let r: [String: Any]
		do { r = try await get("release/\(id.lowercased())", ["inc": "artist-credits"]) } catch let e as StepError where e.message == "MusicBrainz: not found" { SortNames.remember(id, ""); return "" }
		let s = sortNames(r["artist-credit"])
		SortNames.remember(id, s)
		return s
	}

	static func sortNames(_ credit: Any?) -> String {
		(credit as? [[String: Any]] ?? []).map { c in
			let sort = (c["artist"] as? [String: Any])?["sort-name"] as? String ?? ""
			return (sort.isEmpty ? c["name"] as? String ?? "" : sort) + (c["joinphrase"] as? String ?? "")
		}.joined()
	}

	static func get(_ path: String, _ q: [String: String]) async throws -> [String: Any] {
		var c = URLComponents(string: "https://musicbrainz.org/ws/2/\(path)")!
		c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) } + [URLQueryItem(name: "fmt", value: "json")]
		let key = c.url!.absoluteString
		if let hit = cache[key] as? [String: Any] { return hit }
		// Release lookups by ID are kept on disk for 30 days (musicbrainz.py CACHE_DAYS); searches are always asked.
		let file = path.hasPrefix("release/") ? diskCache.appendingPathComponent(SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json") : nil
		if let file, let m = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, -m.timeIntervalSinceNow < 30 * 86400,
			let d = try? Data(contentsOf: file), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { cache[key] = j; return j }
		var r = URLRequest(url: c.url!, timeoutInterval: 20)
		r.setValue("Tagwright/1.0 (+https://github.com/koehntopp/tagwright)", forHTTPHeaderField: "User-Agent")
		// musicbrainz.py: 429/502/503/504, timeouts and dropped connections are retried twice after 5 s (MusicBrainz
		// drops or stalls single requests when it is busy).
		for attempt in 0..<3 {
			await limiter.wait()
			let d: Data, resp: URLResponse
			do { (d, resp) = try await URLSession.shared.data(for: r) } catch let e as URLError where attempt < 2 && e.code != .cancelled {
				try await Task.sleep(for: .seconds(5)); continue
			}
			switch (resp as? HTTPURLResponse)?.statusCode ?? 0 {
			case 200:
				let j = (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
				cache[key] = j
				if let file { try? FileManager.default.createDirectory(at: diskCache, withIntermediateDirectories: true); try? d.write(to: file, options: .atomic) }
				return j
			case 429, 502, 503, 504 where attempt < 2: try await Task.sleep(for: .seconds(5)); continue
			case 404: throw StepError("MusicBrainz: not found")
			case let s: throw StepError("MusicBrainz answered \(s)")
			}
		}
		throw StepError("MusicBrainz did not answer")
	}

	static func parse(_ r: [String: Any]) -> MBHit? {
		guard let id = r["id"] as? String else { return nil }
		let artist = (r["artist-credit"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ") ?? ""
		let li = (r["label-info"] as? [[String: Any]]) ?? []
		let labels = li.compactMap { ($0["label"] as? [String: Any])?["name"] as? String }
		let cats = li.compactMap { $0["catalog-number"] as? String }
		let fmt = (r["media"] as? [[String: Any]])?.first?["format"] as? String ?? ""
		return MBHit(id: id, title: r["title"] as? String ?? "", artist: artist, date: String((r["date"] as? String ?? "").prefix(4)), country: r["country"] as? String ?? "",
			tracks: (r["track-count"] as? Int) ?? (r["media"] as? [[String: Any]])?.reduce(0) { $0 + (($1["track-count"] as? Int) ?? 0) } ?? 0,
			catno: Array(NSOrderedSet(array: cats)).compactMap { $0 as? String }.joined(separator: ", "), label: Array(NSOrderedSet(array: labels)).compactMap { $0 as? String }.joined(separator: ", "), format: fmt, barcode: r["barcode"] as? String ?? "")
	}

	/// ADR 0023: a UUID loads that release; otherwise every word matches the title or an artist. Discogs-ID, barcode and catalogue matches first.
	static func search(query: String, discogsID: String, barcode: String, catno: String) async throws -> [MBHit] {
		let q = query.trimmingCharacters(in: .whitespaces)
		if UUID(uuidString: q) != nil {
			let r = try await get("release/\(q)", ["inc": "labels+media+artist-credits"])
			return parse(r).map { [$0] } ?? []
		}
		var lead: [MBHit] = []
		if let did = Int(discogsID) {
			let r = try? await get("url", ["resource": "https://www.discogs.com/release/\(did)", "inc": "release-rels"])
			for rel in (r?["relations"] as? [[String: Any]] ?? []).prefix(5) {
				if let id = (rel["release"] as? [String: Any])?["id"] as? String, let full = try? await get("release/\(id)", ["inc": "labels+media+artist-credits"]), var h = parse(full) { h.match = "Discogs ID match"; lead.append(h) }
			}
		}
		if lead.isEmpty, !barcode.isEmpty, let j = try? await get("release", ["query": "barcode:\(barcode)", "limit": "5"]) {
			for r in j["releases"] as? [[String: Any]] ?? [] { if var h = parse(r) { h.match = "barcode match"; lead.append(h) } }
		}
		if lead.isEmpty, !catno.isEmpty, catno.lowercased() != "none", let j = try? await get("release", ["query": "catno:\"\(catno)\"", "limit": "2"]) {
			for r in j["releases"] as? [[String: Any]] ?? [] { if var h = parse(r) { h.match = "catalog number match"; lead.append(h) } }
		}
		let words = q.split(separator: " ").map { w in "(release:\(w) OR artist:\(w))" }.joined(separator: " AND ")
		let j = try await get("release", ["query": words.isEmpty ? q : words, "limit": "20"])
		let rest = (j["releases"] as? [[String: Any]] ?? []).compactMap(parse).filter { h in !lead.contains { $0.id == h.id } }
		return lead + rest
	}

	struct Detail {
		var title = "", artist = ""
		var id: String, groupID: String, groupTypes: String, artistIDs: [String], barcode: String, asin: String, country: String, status: String
		var tracks: [DTrack]; var trackArtistIDs: [[String]]
		var year = "", format = "", label = "", catno = "", groupTitle = "", groupFirst = ""
		var artists: [(id: String, name: String)] = []
		var artistSort = ""   // ADR 0112: filled into an empty ALBUMARTISTSORT on Apply
	}

	/// Full release with its tracks (ADR 0078: MusicBrainz tracks carry disc, position on the medium, title, artist, length).
	static func detail(_ id: String) async throws -> Detail {
		let r = try await get("release/\(id)", ["inc": "release-groups+artist-credits+recordings+labels"])
		let g = r["release-group"] as? [String: Any] ?? [:]
		let types = ([g["primary-type"] as? String].compactMap { $0 } + (g["secondary-types"] as? [String] ?? [])).joined(separator: ",")
		let ac = (r["artist-credit"] as? [[String: Any]] ?? []).compactMap { ($0["artist"] as? [String: Any])?["id"] as? String }
		var tracks: [DTrack] = [], ids: [[String]] = []
		for m in r["media"] as? [[String: Any]] ?? [] {
			let disc = (m["position"] as? Int) ?? 1
			for t in m["tracks"] as? [[String: Any]] ?? [] {
				let credit = (t["artist-credit"] as? [[String: Any]] ?? [])
				let artist = credit.map { c in (c["name"] as? String ?? "") + (c["joinphrase"] as? String ?? "") }.joined()
				tracks.append(DTrack(id: tracks.count, disc: disc, number: (t["position"] as? Int) ?? tracks.count + 1, title: t["title"] as? String ?? "", artist: artist,
					seconds: ((t["length"] as? Int) ?? 0) / 1000, subtitle: (m["title"] as? String) ?? ""))
				ids.append(credit.compactMap { ($0["artist"] as? [String: Any])?["id"] as? String })
			}
		}
		var d = Detail(title: r["title"] as? String ?? "", artist: (r["artist-credit"] as? [[String: Any]] ?? []).map { c in (c["name"] as? String ?? "") + (c["joinphrase"] as? String ?? "") }.joined(), id: id, groupID: g["id"] as? String ?? "", groupTypes: types, artistIDs: ac, barcode: r["barcode"] as? String ?? "", asin: r["asin"] as? String ?? "",
			country: r["country"] as? String ?? "", status: r["status"] as? String ?? "", tracks: tracks, trackArtistIDs: ids)
		let li = r["label-info"] as? [[String: Any]] ?? []
		d.year = String((r["date"] as? String ?? "").prefix(4))
		d.format = Array(Set((r["media"] as? [[String: Any]] ?? []).compactMap { $0["format"] as? String })).sorted().joined(separator: ", ")
		d.label = Array(NSOrderedSet(array: li.compactMap { ($0["label"] as? [String: Any])?["name"] as? String })).compactMap { $0 as? String }.prefix(2).joined(separator: ", ")
		d.catno = li.compactMap { $0["catalog-number"] as? String }.first ?? ""
		d.groupTitle = g["title"] as? String ?? ""
		d.groupFirst = String((g["first-release-date"] as? String ?? "").prefix(4))
		d.artistSort = sortNames(r["artist-credit"])
		SortNames.remember(id, d.artistSort)
		d.artists = (r["artist-credit"] as? [[String: Any]] ?? []).compactMap { c in (c["artist"] as? [String: Any]).flatMap { a in (a["id"] as? String).map { ($0, c["name"] as? String ?? a["name"] as? String ?? "") } } }
		return d
	}

	/// languages.py: the sung languages per release track (union over the recording's works), or nil when
	/// MusicBrainz could not be asked. Needs recording-level-rels besides work-rels, or the languages are missing.
	struct LangTrack { var id: String; var disc: Int; var position: Int; var title: String; var languages: [String] }
	static func trackLanguages(_ id: String) async -> [LangTrack]? {
		guard let r = try? await get("release/\(id)", ["inc": "recordings+recording-level-rels+work-rels"]) else { return nil }
		var out: [LangTrack] = []
		for m in r["media"] as? [[String: Any]] ?? [] {
			for t in m["tracks"] as? [[String: Any]] ?? [] {
				var langs: [String] = []
				for rel in (t["recording"] as? [String: Any])?["relations"] as? [[String: Any]] ?? [] {
					guard let w = rel["work"] as? [String: Any] else { continue }
					let l = (w["languages"] as? [String]).flatMap { $0.isEmpty ? nil : $0 } ?? [w["language"] as? String].compactMap { $0 }
					for x in l where !langs.contains(x) { langs.append(x) }
				}
				out.append(LangTrack(id: t["id"] as? String ?? "", disc: m["position"] as? Int ?? 1, position: t["position"] as? Int ?? 0, title: t["title"] as? String ?? "", languages: langs))
			}
		}
		return out
	}

	/// The release track a file is: by MUSICBRAINZ_RELEASETRACKID, else by disc/track when the title agrees
	/// (another edition has the same positions, other songs).
	static func findTrack(_ tracks: [LangTrack], tags t: Tags) -> LangTrack? {
		let rid = t.first("MUSICBRAINZ_RELEASETRACKID").trimmingCharacters(in: .whitespaces)
		if !rid.isEmpty, let hit = tracks.first(where: { $0.id == rid }) { return hit }
		let disc = Int(t.first("DISCNUMBER").split(separator: "/").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 1
		let no = Int(t.first("TRACKNUMBER").split(separator: "/").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
		guard let hit = tracks.first(where: { $0.disc == disc && $0.position == no }) else { return nil }
		return Assign.similarity(hit.title, t.first("TITLE")) >= 0.6 ? hit : nil
	}

	static func release(_ id: String) async -> MBRelease? {
		guard let r = try? await get("release/\(id)", ["inc": "release-groups+url-rels+recordings"]) else { return nil }
		let discogs = (r["relations"] as? [[String: Any]] ?? []).compactMap { rel -> Int? in
			guard let u = (rel["url"] as? [String: Any])?["resource"] as? String, u.contains("discogs.com") && u.contains("/release/") else { return nil }
			return Int(u.components(separatedBy: "/release/").last?.prefix { $0.isNumber } ?? "")
		}
		let n = (r["media"] as? [[String: Any]])?.reduce(0) { $0 + (($1["track-count"] as? Int) ?? 0) } ?? 0
		return MBRelease(id: id, year: String((r["date"] as? String ?? "").prefix(4)), tracks: n, discogsIDs: discogs, group: (r["release-group"] as? [String: Any])?["title"] as? String ?? "")
	}
}
