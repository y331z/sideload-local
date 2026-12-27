import XCTest
@testable import SoloLogic

final class OneTimePasswordTests: XCTestCase {
    /// Valeurs officielles de la RFC 6238 (annexe B).
    func testOfficialCodes() {
        let cases: [(Double, OTPAccount.Algorithm, String)] = [
            (59, .sha1, "94287082"), (59, .sha256, "46119246"), (59, .sha512, "90693936"),
            (1_111_111_109, .sha1, "07081804"), (1_111_111_109, .sha256, "68084774"), (1_111_111_109, .sha512, "25091201"),
            (20_000_000_000, .sha1, "65353130"), (20_000_000_000, .sha256, "77737706"), (20_000_000_000, .sha512, "47863826")
        ]
        let sizes: [OTPAccount.Algorithm: Int] = [.sha1: 20, .sha256: 32, .sha512: 64]
        for (time, algorithm, expected) in cases {
            let key = String(repeating: "1234567890", count: 7).prefix(sizes[algorithm]!)
            var account = OTPAccount(issuer: "", name: "", secret: Data(key.utf8))
            account.algorithm = algorithm
            account.digits = 8
            XCTAssertEqual(account.code(at: Date(timeIntervalSince1970: time)), expected, "\(algorithm) \(time)")
        }
    }

    func testReadsLink() throws {
        let account = try OTPAccount(link: "otpauth://totp/GitHub:moi%40exemple.com?secret=JBSWY3DPEHPK3PXP&issuer=GitHub&digits=8&period=60&algorithm=SHA256")
        XCTAssertEqual(account.issuer, "GitHub")
        XCTAssertEqual(account.name, "moi@exemple.com")
        XCTAssertEqual(account.digits, 8)
        XCTAssertEqual(account.period, 60)
        XCTAssertEqual(account.algorithm, .sha256)
    }

    func testIssuerFromLabel() throws {
        let account = try OTPAccount(link: "otpauth://totp/Site: moi?secret=JBSWY3DPEHPK3PXP".replacingOccurrences(of: " ", with: "%20"))
        XCTAssertEqual(account.issuer, "Site")
        XCTAssertEqual(account.name, "moi")
    }

    func testLinkRoundTrip() throws {
        var account = try OTPAccount(issuer: "Café & Co", name: "a+b@exemple.com", key: "jbsw y3dp ehpk 3pxp")
        account.digits = 7
        let copy = try OTPAccount(link: account.link)
        XCTAssertEqual(copy.issuer, account.issuer)
        XCTAssertEqual(copy.name, account.name)
        XCTAssertEqual(copy.secret, account.secret)
        XCTAssertEqual(copy.digits, 7)
    }

    func testRefusals() {
        func problem(_ link: String) -> OTPAccount.Problem? {
            do { _ = try OTPAccount(link: link); return nil } catch { return error as? OTPAccount.Problem }
        }
        XCTAssertEqual(problem("https://exemple.com"), .notOTP)
        XCTAssertEqual(problem("otpauth://hotp/x?secret=JBSWY3DP&counter=1"), .counterBased)
        XCTAssertEqual(problem("otpauth://totp/x?secret=0189"), .badSecret)
        XCTAssertEqual(problem("otpauth://totp/x"), .badSecret)
        XCTAssertEqual(problem("otpauth://totp/x?secret=JBSWY3DP&digits=99"), .unsupported)
        XCTAssertEqual(problem("otpauth://totp/x?secret=JBSWY3DP&period=0"), .unsupported)
    }

    func testRemaining() {
        let account = OTPAccount(issuer: "", name: "", secret: Data([1]))
        XCTAssertEqual(account.remaining(at: Date(timeIntervalSince1970: 60)), 30)
        XCTAssertEqual(account.remaining(at: Date(timeIntervalSince1970: 89)), 1)
    }

    /// Valeurs officielles de la RFC 4648.
    func testBase32() {
        for (plain, coded) in [("f", "MY"), ("fo", "MZXQ"), ("foo", "MZXW6"), ("foob", "MZXW6YQ"), ("fooba", "MZXW6YTB"), ("foobar", "MZXW6YTBOI")] {
            XCTAssertEqual(Base32.encode(Data(plain.utf8)), coded)
            XCTAssertEqual(Base32.decode(coded), Data(plain.utf8))
        }
        let long = Data((0..<200).map { UInt8($0) })
        XCTAssertEqual(Base32.decode(Base32.encode(long)), long)
        XCTAssertNil(Base32.decode("MZXW1"))
    }
}

final class QRPayloadTests: XCTestCase {
    func testKinds() {
        XCTAssertEqual(QRPayload("https://exemple.com/a"), .link(URL(string: "https://exemple.com/a")!))
        XCTAssertEqual(QRPayload("bonjour"), .text("bonjour"))
        // Un schéma inconnu ne doit pas être proposé à l'ouverture.
        XCTAssertEqual(QRPayload("javascript:alert(1)"), .text("javascript:alert(1)"))
        XCTAssertEqual(QRPayload("otpauth://totp/x?secret=AA"), .otp("otpauth://totp/x?secret=AA"))
    }

    func testWiFi() {
        XCTAssertEqual(QRPayload("WIFI:T:WPA;S:Maison;P:abc123;;"), .wifi(WiFiNetwork(name: "Maison", password: "abc123")))
        XCTAssertEqual(WiFiNetwork("WIFI:S:Libre;T:nopass;;")?.password, "")
        XCTAssertEqual(WiFiNetwork("WIFI:S:x;P:y")?.password, "y")
        XCTAssertNil(WiFiNetwork("WIFI:T:WPA;P:abc;;"))
    }

    func testWiFiRoundTrip() {
        let network = WiFiNetwork(name: #"Chez;Moi:"5G",\"#, password: #"a\;b:c,d""#, hidden: true)
        XCTAssertEqual(WiFiNetwork(network.payload), network)
    }
}

final class TextToolsTests: XCTestCase {
    func testTransforms() {
        XCTAssertEqual(TextTransform.noAccents.apply("Élève où ça"), "Eleve ou ca")
        XCTAssertEqual(TextTransform.trimLines.apply(" a \n\n b"), "a\nb")
        XCTAssertEqual(TextTransform.sortLines.apply("b10\nb2\na"), "a\nb2\nb10")
        XCTAssertEqual(TextTransform.uniqueLines.apply("a\nb\na"), "a\nb")
        XCTAssertEqual(TextTransform.sha256.apply("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testRoundTrips() {
        let text = "Ça va ? 100 % & plus + 🎉"
        XCTAssertEqual(TextTransform.base64Encode.apply(text).flatMap(TextTransform.base64Decode.apply), text)
        XCTAssertEqual(TextTransform.urlEncode.apply(text).flatMap(TextTransform.urlDecode.apply), text)
        XCTAssertEqual(TextTransform.base64Decode.apply("Zm9vYg"), "foob")
    }

    func testRefusals() {
        XCTAssertNil(TextTransform.base64Decode.apply("pas du base64 !"))
        XCTAssertNil(TextTransform.prettyJSON.apply("{oups"))
        XCTAssertNil(TextTransform.urlDecode.apply("100%"))
        XCTAssertNotNil(TextTransform.prettyJSON.apply(#"{"b":1,"a":[1,2]}"#))
    }

    func testCount() {
        XCTAssertEqual(TextCount(""), TextCount(""))
        XCTAssertEqual(TextCount("").lines, 0)
        let count = TextCount("un deux\ntrois 👨‍👩‍👧")
        XCTAssertEqual([count.characters, count.words, count.lines], [15, 4, 2])
    }

    func testPasswords() {
        for length in [8, 20, 40] {
            let text = PasswordMaker.make(length: length, digits: true, symbols: true)
            XCTAssertEqual(text.count, length)
            XCTAssertTrue(text.contains { PasswordMaker.digits.contains($0) })
            XCTAssertTrue(text.contains { PasswordMaker.symbols.contains($0) })
        }
        XCTAssertFalse(PasswordMaker.make(length: 40, digits: false, symbols: false).contains { !PasswordMaker.letters.contains($0) })
    }
}

final class RouteTests: XCTestCase {
    private let paris = GeoPoint(latitude: 48.8584, longitude: 2.2945)

    func testMoveAndDistance() {
        let there = paris.moved(bearing: 90, meters: 500)
        XCTAssertEqual(paris.distance(to: there), 500, accuracy: 0.5)
        XCTAssertEqual(paris.bearing(to: there), 90, accuracy: 0.1)
    }

    func testPathStaysOnTheLine() throws {
        let path = try XCTUnwrap(RoutePath([paris, paris.moved(bearing: 0, meters: 100), paris.moved(bearing: 0, meters: 300)]))
        XCTAssertEqual(path.length, 300, accuracy: 0.5)
        XCTAssertEqual(paris.distance(to: path.point(at: 150)), 150, accuracy: 0.5)
        XCTAssertNil(RoutePath([paris]))
    }

    func testGPXRoundTrip() throws {
        let points = [paris, paris.moved(bearing: 45, meters: 80)]
        let read = try XCTUnwrap(GPX.parse(Data(GPX.write(name: "A & B", points: points).utf8)))
        XCTAssertEqual(read.name, "A & B")
        XCTAssertEqual(read.points.count, 2)
        XCTAssertLessThan(read.points[1].distance(to: points[1]), 0.5)
    }
}

final class DirectLinksTests: XCTestCase {
    private let ipa = URL(string: "https://localhost:5000/ab/app.ipa")!

    func testManifest() {
        let data = DirectLinks.manifest(bundleID: "a.b", name: "É & <x>", version: "1.0", ipa: ipa, icon: nil)
        XCTAssertTrue(DirectLinks.matches(data, bundleID: "a.b", ipa: ipa))
        XCTAssertFalse(DirectLinks.matches(data, bundleID: "a.c", ipa: ipa))
        XCTAssertFalse(DirectLinks.matches(data, bundleID: "a.b", ipa: URL(string: "https://ailleurs.example/app.ipa")!))
        XCTAssertFalse(DirectLinks.matches(Data("<html>".utf8), bundleID: "a.b", ipa: ipa))
    }

    func testExternalAddressSurvivesTwoEncodings() throws {
        let url = try XCTUnwrap(DirectLinks.external(DirectLinks.defaultServer, bundleID: "a.b", name: "Tom & Jerry + 1 é", version: "2", ipa: ipa))
        let values = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["name"], "Tom & Jerry + 1 é")
        XCTAssertEqual(values["fetchurl"], ipa.absoluteString)
        let link = try XCTUnwrap(DirectLinks.install(manifest: url))
        let items = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.map(\.name), ["action", "url"])
        XCTAssertEqual(items[1].value, url.absoluteString)
    }

    func testBadTemplates() {
        for text in ["http://x.fr/?b={bundleid}&u={url}", "https://x.fr/?u={url}", "https://x.fr/?b={bundleid}", ""] {
            XCTAssertNil(DirectLinks.external(text, bundleID: "a", name: "n", version: "1", ipa: ipa), text)
        }
    }

    func testProfile() throws {
        let pem = "-----BEGIN CERTIFICATE-----\nAQID\nBA==\n-----END CERTIFICATE-----\n\n-----BEGIN PRIVATE KEY-----\nSECRET\n-----END PRIVATE KEY-----"
        let certificate = try XCTUnwrap(DirectLinks.certificate(pem: pem))
        XCTAssertEqual(certificate, Data([1, 2, 3, 4]))
        let data = DirectLinks.profile(certificate: certificate)
        // La clé privée ne doit jamais sortir dans le profil.
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("SECRET"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual((plist["PayloadContent"] as? [[String: Any]])?.first?["PayloadContent"] as? Data, certificate)
    }
}

final class LinkGrabberTests: XCTestCase {
    private let base = URL(string: "https://exemple.com/apps/index.html")!

    func testPage() {
        let page = """
        <meta content="Mon dépôt"><link href="/style.css"><a href="Delta.ipa">Delta</a><a href='../files/App%20Un.ipa?x=1&amp;y=2'>Un</a>
        <a href="https://github.com/moi/app/releases/latest">GitHub</a><a href="https://github.com/features/actions">non</a>
        <a href="altstore://source?url=https%3A%2F%2Fexemple.com%2Fsource">AltStore</a>
        <a href="feather://source/https://exemple.com/repo.json">Feather</a>
        <a href="itms-services://?action=download-manifest&amp;url=https://exemple.com/m.plist">Installer</a>
        <script>var x = {"down":"https:\\/\\/cdn.exemple.com\\/b.ipa","m":"/manifest.json","t":"tweak.deb"}</script>
        <a href="/telecharger#haut">Page</a><a href="https://autre.com/page">Ailleurs</a><a href="mailto:a@b.fr">Mail</a>
        """
        let found = LinkGrabber.read(page, base: base)
        XCTAssertEqual(found.apps.map(\.absoluteString), ["https://exemple.com/apps/Delta.ipa", "https://exemple.com/files/App%20Un.ipa?x=1&y=2", "https://cdn.exemple.com/b.ipa"])
        XCTAssertEqual(found.sources.map(\.absoluteString), ["https://exemple.com/source", "https://exemple.com/repo.json"])
        XCTAssertEqual(found.repositories, ["moi/app"])
        XCTAssertEqual(found.manifests.map(\.absoluteString), ["https://exemple.com/m.plist"])
        XCTAssertEqual(found.tweaks.map(\.absoluteString), ["https://exemple.com/apps/tweak.deb"])
        XCTAssertEqual(found.pages.map(\.absoluteString), ["https://exemple.com/telecharger"])
    }

    func testOtherLinks() {
        func apps(_ link: String) -> [String] { LinkGrabber.classify(link, base: base).apps.map(\.absoluteString) }
        XCTAssertEqual(apps("apple-magnifier://install?url=https://a.fr/x.ipa"), ["https://a.fr/x.ipa"])
        XCTAssertEqual(apps("https://sourceforge.net/p/App.ipa/download"), ["https://sourceforge.net/p/App.ipa/download"])
        XCTAssertEqual(apps("https://t.co/r?url=https%3A%2F%2Fa.fr%2Fx.ipa&s=1"), ["https://a.fr/x.ipa"])
        XCTAssertTrue(LinkGrabber.classify("javascript:void(0)", base: base).isEmpty)
        XCTAssertEqual(LinkGrabber.completed(" exemple.dev "), "https://exemple.dev")
        XCTAssertEqual(LinkGrabber.completed("moi/depot"), "moi/depot")
        XCTAssertEqual(LinkGrabber.completed("http://a.fr"), "http://a.fr")
    }

    func testManifestAndTweaks() {
        let plist: [String: Any] = ["items": [["assets": [["kind": "display-image", "url": "https://a.fr/i.png"], ["kind": "software-package", "url": "https://a.fr/x.ipa"]]]]]
        let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertEqual(data.flatMap(LinkGrabber.package(inManifest:))?.absoluteString, "https://a.fr/x.ipa")
        let tweaks = InjectedTweaks(files: ["CydiaSubstrate", "MonTweak.dylib", "libellekit.dylib", "ellekit.deb"])
        XCTAssertTrue(InjectedTweaks(files: ["ellekit.deb"]).isEmpty)
        XCTAssertEqual(tweaks.tweaks, ["MonTweak"])
        XCTAssertEqual(tweaks.engines, ["CydiaSubstrate", "libellekit"])
    }
}

final class RemoteZipTests: XCTestCase {
    private let archive = Data(base64Encoded: "UEsDBBQAAAAIAKdpmF0m8NsAFgAAAIgTAAAPAAAAUGF5bG9hZC9ULmFwcC9U7cExAQAAAMKg2otvCj+gAAAAAIC3AVBLAwQUAAAACACnaZhdVXkzSQoAAAAIAAAAGAAAAFBheWxvYWQvVC5hcHAvSW5mby5wbGlzdLMpyMksLtG3AwBQSwMEFAAAAAgAp2mYXXtUVCUOAAAADAAAACEAAABQYXlsb2FkL1QuYXBwL0FwcEljb242MHg2MEAyeC5wbmdLL0rMS0nVzUzOz0sFAFBLAwQUAAAACACnaZhdHrriPggAAAAGAAAAGwAAAFBheWxvYWQvVC5hcHAvQXBwSWNvbjI5LnBuZytILcksSQUAUEsDBBQAAAAIAKdpmF0PBGf1BQAAAAMAAAAoAAAAUGF5bG9hZC9ULmFwcC9QbHVnSW5zL0UuYXBwZXgvSW5mby5wbGlzdMvLzwMAUEsDBBQAAAAIAKdpmF3MOw+pBQAAAAMAAAAkAAAAUGF5bG9hZC9ULmFwcC9GcmFtZXdvcmtzL1R3ZWFrLmR5bGliy8lMAgBQSwECFAMUAAAACACnaZhdJvDbABYAAACIEwAADwAAAAAAAAAAAAAAgAEAAAAAUGF5bG9hZC9ULmFwcC9UUEsBAhQDFAAAAAgAp2mYXVV5M0kKAAAACAAAABgAAAAAAAAAAAAAAIABQwAAAFBheWxvYWQvVC5hcHAvSW5mby5wbGlzdFBLAQIUAxQAAAAIAKdpmF17VFQlDgAAAAwAAAAhAAAAAAAAAAAAAACAAYMAAABQYXlsb2FkL1QuYXBwL0FwcEljb242MHg2MEAyeC5wbmdQSwECFAMUAAAACACnaZhdHrriPggAAAAGAAAAGwAAAAAAAAAAAAAAgAHQAAAAUGF5bG9hZC9ULmFwcC9BcHBJY29uMjkucG5nUEsBAhQDFAAAAAgAp2mYXQ8EZ/UFAAAAAwAAACgAAAAAAAAAAAAAAIABEQEAAFBheWxvYWQvVC5hcHAvUGx1Z0lucy9FLmFwcGV4L0luZm8ucGxpc3RQSwECFAMUAAAACACnaZhdzDsPqQUAAAADAAAAJAAAAAAAAAAAAAAAgAFcAQAAUGF5bG9hZC9ULmFwcC9GcmFtZXdvcmtzL1R3ZWFrLmR5bGliUEsFBgAAAAAGAAYAwwEAAKMBAAAAAA==")!

    func testPieces() async throws {
        let archive = self.archive
        // La table entière dans la fin du fichier, puis seulement une partie : même résultat.
        for tail in [archive.count, 60] {
            var asked = 0
            let pieces = try await RemoteZip.pieces(tail: archive.suffix(tail), total: archive.count) { range in
                asked += range.count
                return archive.subdata(in: range)
            }
            for piece in pieces { XCTAssertEqual(piece.data, archive.subdata(in: piece.offset..<(piece.offset + piece.data.count))) }
            let table = try XCTUnwrap(RemoteZip.table(tail: archive, total: archive.count))
            let entries = RemoteZip.entries(table: archive.subdata(in: table))
            XCTAssertEqual(entries.count, 6)
            XCTAssertEqual(RemoteZip.useful(entries).map(\.name), ["Payload/T.app/Info.plist", "Payload/T.app/AppIcon60x60@2x.png", "Payload/T.app/AppIcon29.png"])
            XCTAssertTrue(pieces.contains { $0.offset == entries[1].offset })
        }
    }

    func testNotAnArchive() async {
        do {
            _ = try await RemoteZip.pieces(tail: Data("<html>pas une archive, une page d'erreur</html>".utf8), total: 47) { _ in Data() }
            XCTFail("aurait dû échouer")
        } catch {}
    }

    /// Essai sur une vraie IPA : SOLO_IPA=fichier SOLO_OUT=sortie swift test
    func testRealFile() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let source = environment["SOLO_IPA"], let out = environment["SOLO_OUT"] else { throw XCTSkip("pas d'IPA donnée") }
        let data = try Data(contentsOf: URL(fileURLWithPath: source))
        let pieces = try await RemoteZip.pieces(tail: data.suffix(RemoteZip.tailSize), total: data.count) { data.subdata(in: $0) }
        var result = Data(count: data.count)
        for piece in pieces { result.replaceSubrange(piece.offset..<(piece.offset + piece.data.count), with: piece.data) }
        try result.write(to: URL(fileURLWithPath: out))
        print("lu : \(pieces.reduce(0) { $0 + $1.data.count }) sur \(data.count)")
    }
}

final class ParallelTests: XCTestCase {
    func testOrderAndParallelism() async {
        let start = Date()
        let results = await inParallel(Array(0..<20)) { n -> Int in
            try? await Task.sleep(nanoseconds: UInt64(20 - n) * 10_000_000)
            return n * 2
        }
        XCTAssertEqual(results.map(\.0), Array(0..<20))
        XCTAssertEqual(results.map(\.1), (0..<20).map { $0 * 2 })
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }
}

final class StoreChartsTests: XCTestCase {
    private let entry = """
    {"im:name":{"label":"App Une"},"im:image":[{"label":"https://a.fr/53.png"},{"label":"https://a.fr/100.png"}],"im:price":{"label":"Obtenir","attributes":{"amount":"0.00","currency":"EUR"}},"im:artist":{"label":"Studio"},"id":{"label":"https://apps.apple.com/fr/app/id42","attributes":{"im:id":"42","im:bundleId":"com.a.une"}}}
    """

    func testChart() throws {
        let expected = ChartApp(id: 42, bundleID: "com.a.une", name: "App Une", developer: "Studio", icon: URL(string: "https://a.fr/100.png"), isFree: true)
        // Une liste, puis une seule app (sans liste), puis rien.
        for (json, result) in [("{\"feed\":{\"entry\":[\(entry)]}}", [expected]), ("{\"feed\":{\"entry\":\(entry)}}", [expected]), ("{\"feed\":{}}", [])] {
            XCTAssertEqual(ChartApp.parse(try JSONSerialization.jsonObject(with: Data(json.utf8))), result)
        }
    }

    func testAddresses() {
        XCTAssertEqual(StoreGenre.social.chart(country: "FR")?.absoluteString, "https://itunes.apple.com/fr/rss/topfreeapplications/limit=100/genre=6005/json")
        XCTAssertEqual(StoreGenre.all.chart(country: "be", limit: 10)?.absoluteString, "https://itunes.apple.com/be/rss/topfreeapplications/limit=10/json")
    }
}

final class HomeCountryTests: XCTestCase {
    func testCountry() {
        // Région des réglages sur les États-Unis, mais iPhone en France.
        XCTAssertEqual(HomeCountry.code(timeZone: "Europe/Paris", region: "US"), "fr")
        for (zone, country) in [("Europe/Brussels", "be"), ("Europe/Zurich", "ch"), ("America/Toronto", "ca"), ("Africa/Algiers", "dz"),
                                ("Africa/Casablanca", "ma"), ("Indian/Reunion", "fr"), ("America/Guadeloupe", "fr"), ("Europe/Monaco", "fr"), ("Asia/Dhaka", "us"), ("America/New_York", "us"), ("Asia/Calcutta", "in")] {
            XCTAssertEqual(HomeCountry.code(timeZone: zone, region: "US"), country, zone)
        }
        XCTAssertEqual(HomeCountry.code(timeZone: "GMT", region: "BE"), "be")
        XCTAssertEqual(HomeCountry.code(timeZone: "GMT", region: "RE"), "fr")
        XCTAssertEqual(HomeCountry.code(timeZone: "GMT", region: nil), "fr")
    }
}

final class VersionSortTests: XCTestCase {
    func testGroupName() {
        for name in ["Halide", "Halide 3.5.2", "halide v3.5.2", "Halide (3.5.2)", "Halide - 3.5.2"] {
            XCTAssertEqual(VersionSort.groupName(name, version: "3.5.2"), "halide", name)
        }
        // Deux mods différents restent séparés.
        XCTAssertNotEqual(VersionSort.groupName("Spotify (Chroma)", version: "9.2.2"), VersionSort.groupName("Spotify", version: "9.2.2"))
        XCTAssertEqual(VersionSort.groupName("1.0", version: "1.0"), "1.0")
        XCTAssertEqual(VersionSort.groupName("App", version: ""), "app")
    }

    func testOrder() {
        let day = Date(timeIntervalSince1970: 0)
        let list: [(version: String, date: Date?)] = [("3.4.1", nil), ("3.10.0", nil), ("3.5.2", nil), ("3.5", nil), ("v4.0", nil), ("3.5.0-beta2", nil)]
        XCTAssertEqual(list.sorted { VersionSort.isNewer($0, than: $1) }.map(\.version).prefix(3), ["v4.0", "3.10.0", "3.5.2"])
        // Même numéro : la date décide.
        XCTAssertTrue(VersionSort.isNewer(("2.0", day.addingTimeInterval(60)), than: ("2.0", day)))
        XCTAssertFalse(VersionSort.isNewer(("2.0", day), than: ("2.0", day)))
    }
}

final class VariantNameTests: XCTestCase {
    func testTitle() {
        XCTAssertEqual(VariantName.title(["Halide", "Halide (Ombre 1.0.0 b29)", "Halide (Lune 1.5.1)"]), "Halide")
        XCTAssertEqual(VariantName.title(["NotesFaucon", "NotesFaucon", "NotesAigle", "iota6.0-13.1.0"]), "Notes")
        XCTAssertEqual(VariantName.title(["Halide", "OmbreHalide", "Halide++"]), "Halide")
        XCTAssertEqual(VariantName.title(["Manic EMU v2.1.0"]), "Manic EMU")
        XCTAssertEqual(VariantName.title(["Fruit Ninja 2"]), "Fruit Ninja 2")
        XCTAssertEqual(VariantName.title(["3D Scanner"]), "3D Scanner")
        XCTAssertEqual(VariantName.title(["Halide (Ombre)", "Halide (Lune)"]), "Halide")
    }

    func testParse() {
        let cases: [(String, String, String, String)] = [
            ("Halide (Ombre 1.0.5 b5)", "Halide", "Ombre", "1.0.5 b5"), ("Halide (Ombre 1.5.1 · sans widget)", "Halide", "Ombre", "1.5.1 · sans widget"),
            ("Halide (Ombre+Lune+Pic)", "Halide", "Ombre+Lune+Pic", ""), ("NotesFaucon", "Notes", "Faucon", ""), ("Halide", "Halide", "", ""),
            ("Halide 3.5.2", "Halide", "", "3.5.2"), ("Halide - Ombre v2.0", "Halide", "Ombre", "2.0"), ("Halide v3.5", "Halide", "", "3.5"),
            ("iota6.0-13.1.0", "Notes", "iota", "6.0-13.1.0"), ("Ombre for Halide", "Halide", "Ombre", ""),
            ("Ombre (v1.0.0 Beta 18)", "Halide", "Ombre", "1.0.0 Beta 18")
        ]
        for (name, title, tweak, build) in cases {
            let result = VariantName.parse(name, title: title)
            XCTAssertEqual(result.tweak, tweak, name)
            XCTAssertEqual(result.build, build, name)
        }
    }
}

final class TelegramTests: XCTestCase {
    func testLinks() {
        func read(_ text: String) -> TelegramLink? { URL(string: text).flatMap { TelegramLink($0) } }
        XCTAssertEqual(read("https://t.me/moncanal"), TelegramLink(channel: "moncanal"))
        XCTAssertEqual(read("https://t.me/s/moncanal?before=12"), TelegramLink(channel: "moncanal"))
        XCTAssertEqual(read("https://telegram.me/moncanal/515"), TelegramLink(channel: "moncanal", message: 515))
        XCTAssertEqual(read("https://t.me/c/123456/7"), TelegramLink(channel: "c/123456", message: 7))
        XCTAssertEqual(read("https://t.me/c/123456/7").map { $0.post(8).absoluteString }, "https://t.me/c/123456/8")
        for bad in ["https://t.me/+AbCdEf", "https://t.me/joinchat/AbC", "https://t.me/", "https://exemple.com/moncanal", "https://t.me/addstickers/x"] {
            XCTAssertNil(read(bad), bad)
        }
        XCTAssertEqual(LinkGrabber.completed("@moncanal"), "https://t.me/moncanal")
        XCTAssertEqual(LinkGrabber.completed("t.me/moncanal"), "https://t.me/moncanal")
    }

    func testPage() {
        let html = """
        <meta property="og:title" content="Mes apps &amp; jeux">
        <div class="tgme_widget_message" data-post="moncanal/515"><a href="https://t.me/moncanal">x</a>
        <a class="tgme_widget_message_document_wrap" href="https://t.me/moncanal/515">
          <div class="tgme_widget_message_document_title accent_color" dir="auto">Halide_3.5.2_Ombre.ipa</div>
          <div class="tgme_widget_message_document_extra" dir="auto">61.8 MB</div></a>
        <div class="tgme_widget_message_text js-message_text" dir="auto">Nouvelle version<br/>Ici : <a href="https://exemple.com/a.ipa?x=1&amp;y=2">lien</a></div>
        <time datetime="2026-12-26T10:00:00+00:00" class="time">10:00</time></div>
        <div data-post="moncanal/516"><div class="tgme_widget_message_text js-message_text" dir="auto">Bonjour</div></div>
        """
        XCTAssertEqual(TelegramPage.title(html), "Mes apps & jeux")
        let posts = TelegramPage.posts(html)
        XCTAssertEqual(posts.map(\.id), [515, 516])
        guard posts.count == 2 else { return }
        XCTAssertEqual(posts[0].file, "Halide_3.5.2_Ombre.ipa")
        XCTAssertTrue(posts[0].isApp)
        XCTAssertEqual(posts[0].size, Int64(61.8 * 1_048_576))
        XCTAssertEqual(posts[0].links, ["https://exemple.com/a.ipa?x=1&y=2"])
        XCTAssertEqual(posts[0].text, "Nouvelle version\nIci : lien")
        XCTAssertGreaterThan(posts[0].date, 0)
        XCTAssertFalse(posts[1].isApp)
    }

    /// Vraies pages de t.me, si elles ont été enregistrées (variable TG_PAGES).
    func testRealPages() throws {
        guard let folder = ProcessInfo.processInfo.environment["TG_PAGES"] else { throw XCTSkip("pas de pages") }
        for file in try FileManager.default.contentsOfDirectory(atPath: folder) where file.hasSuffix(".html") {
            let html = try String(contentsOfFile: folder + "/" + file, encoding: .utf8)
            let start = Date(), posts = TelegramPage.posts(html)
            print("PAGE", file, TelegramPage.title(html) ?? "-", posts.count, posts.filter { !$0.file.isEmpty }.count,
                  posts.last.map { "\($0.id) \($0.date) \($0.file) \($0.size) \($0.links.prefix(1)) \($0.text.prefix(40))" } ?? "-", Date().timeIntervalSince(start))
        }
    }

    func testFileTitle() {
        let cases = [("Halide_3.5.2_Ombre_1.0.ipa", "Halide (Ombre 1.0)", "3.5.2"), ("Halide-v3.5.2.ipa", "Halide", "3.5.2"),
                     ("Halide (Ombre 1.0) 3.5.2.ipa", "Halide (Ombre 1.0)", "3.5.2"), ("Fruit Ninja 2.ipa", "Fruit Ninja 2", ""),
                     ("@moncanal_Halide_3.5.ipa", "Halide", "3.5"), ("3.5.ipa", "3.5", "3.5")]
        for (file, name, version) in cases {
            let result = FileTitle.read(file)
            XCTAssertEqual(result.name, name, file)
            XCTAssertEqual(result.version, version, file)
        }
        XCTAssertEqual(FileTitle.read("Halide.ipa", text: "Halide\nVersion : 4.1.2 stable").version, "4.1.2")
    }
}

final class PostInfoTests: XCTestCase {
    func testMessage() {
        let info = PostInfo("🔥♻️Updated♻️🔥\n🔥✅Halide (Ombre 0.61.0)✅🔥\nVersion: 9.1.90\nPrice: Free\nDescription: Tweaks: Ombre, Lune\n\n🗂Size: 59.58 MB\n⚙️Bundle ID: com.exemple.halide\niOS Requirement: iOS 15.0")
        XCTAssertEqual(info.title, "Halide (Ombre 0.61.0)")
        XCTAssertEqual(info.version, "9.1.90")
        XCTAssertEqual(info.bundleID, "com.exemple.halide")
        XCTAssertEqual(info.tweaks, ["Ombre", "Lune"])
        XCTAssertTrue(PostInfo("Bonjour à tous").isEmpty)
        XCTAssertNil(PostInfo("Bundle ID: rien").bundleID)
        XCTAssertTrue(PostInfo.speaks("🔥Halide: Photos and Video🔥", of: "Halide Photos and Video"))
        XCTAssertFalse(PostInfo.speaks("Autre app", of: "Halide"))
    }

    /// Vrais messages, s'ils ont été enregistrés (variable TG_PAGES).
    func testRealMessages() throws {
        guard let folder = ProcessInfo.processInfo.environment["TG_PAGES"] else { throw XCTSkip("pas de pages") }
        for file in try FileManager.default.contentsOfDirectory(atPath: folder).sorted() where file.hasSuffix(".html") {
            let posts = TelegramPage.posts(try String(contentsOfFile: folder + "/" + file, encoding: .utf8)).map { PostInfo($0.text) }
            print("FICHES", file, posts.count, "id", posts.filter { $0.bundleID != nil }.count, "version", posts.filter { !$0.version.isEmpty }.count,
                  posts.suffix(3).map { "\($0.title ?? "-") | \($0.version) | \($0.bundleID ?? "-") | \($0.tweaks.prefix(3))" })
        }
    }
}
