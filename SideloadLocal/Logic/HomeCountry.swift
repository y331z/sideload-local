import Foundation

/// Pays où se trouve l'iPhone, d'après son fuseau horaire.
///
/// La région choisie dans Réglages ne suffit pas : on peut la mettre sur « États-Unis » pour une
/// fonction d'iOS et vivre en France. L'adresse IP demanderait un site de plus, et un VPN la change.
enum HomeCountry {
    /// Code à deux lettres, en minuscules (« fr »). `region` : région des réglages, si le fuseau ne dit rien.
    static func code(timeZone: String = TimeZone.current.identifier, region: String?) -> String {
        store(countries[timeZone]) ?? store(region?.lowercased()) ?? "fr"
    }

    /// App Store de ce pays : le sien, celui du pays auquel il est rattaché, ou nil s'il n'en a pas.
    private static func store(_ country: String?) -> String? {
        guard let country, !withoutStore.contains(country) else { return nil }
        return attached[country] ?? country
    }

    /// Territoires sans App Store à eux (vérifié chez Apple le 26 décembre 2026).
    private static let attached: [String: String] = {
        let groups = ["fr": "re gp mq gf nc pf yt pm bl mf wf tf mc ad", "nl": "aw cw sx bq", "us": "pr gu vi as mp um", "gb": "gg im je gi sh fk pn",
                      "ch": "li", "it": "sm va", "dk": "fo gl", "no": "sj", "fi": "ax", "au": "ki nf cc cx", "nz": "ck nu tk"]
        var result: [String: String] = [:]
        for (store, places) in groups { for place in places.split(separator: " ") { result[String(place)] = store } }
        return result
    }()

    private static let withoutStore = Set("aq bd bi cf cu dj eh er et gn gq gs ht io ir km kp ls mh ps sd so ss sy tg tl tv ws".split(separator: " ").map(String.init))

    private static let countries: [String: String] = {
        var result: [String: String] = [:]
        for line in table.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            for zone in parts.dropFirst() { result[zone] = parts[0] }
        }
        return result
    }()

    /// Table publique des fuseaux (IANA, zone.tab), un pays par ligne.
    private static let table = """
    ad Europe/Andorra
    ae Asia/Dubai
    af Asia/Kabul
    ag America/Antigua
    ai America/Anguilla
    al Europe/Tirane
    am Asia/Yerevan
    ao Africa/Luanda
    aq Antarctica/Casey Antarctica/Davis Antarctica/DumontDUrville Antarctica/Mawson Antarctica/McMurdo Antarctica/Palmer Antarctica/Rothera Antarctica/Syowa Antarctica/Troll Antarctica/Vostok
    ar America/Argentina/Buenos_Aires America/Argentina/Catamarca America/Argentina/Cordoba America/Argentina/Jujuy America/Argentina/La_Rioja America/Argentina/Mendoza America/Argentina/Rio_Gallegos America/Argentina/Salta America/Argentina/San_Juan America/Argentina/San_Luis America/Argentina/Tucuman America/Argentina/Ushuaia America/Buenos_Aires
    as Pacific/Pago_Pago
    at Europe/Vienna
    au Antarctica/Macquarie Australia/Adelaide Australia/Brisbane Australia/Broken_Hill Australia/Darwin Australia/Eucla Australia/Hobart Australia/Lindeman Australia/Lord_Howe Australia/Melbourne Australia/Perth Australia/Sydney
    aw America/Aruba
    ax Europe/Mariehamn
    az Asia/Baku
    ba Europe/Sarajevo
    bb America/Barbados
    bd Asia/Dhaka
    be Europe/Brussels
    bf Africa/Ouagadougou
    bg Europe/Sofia
    bh Asia/Bahrain
    bi Africa/Bujumbura
    bj Africa/Porto-Novo
    bl America/St_Barthelemy
    bm Atlantic/Bermuda
    bn Asia/Brunei
    bo America/La_Paz
    bq America/Kralendijk
    br America/Araguaina America/Bahia America/Belem America/Boa_Vista America/Campo_Grande America/Cuiaba America/Eirunepe America/Fortaleza America/Maceio America/Manaus America/Noronha America/Porto_Velho America/Recife America/Rio_Branco America/Santarem America/Sao_Paulo
    bs America/Nassau
    bt Asia/Thimphu
    bw Africa/Gaborone
    by Europe/Minsk
    bz America/Belize
    ca America/Atikokan America/Blanc-Sablon America/Cambridge_Bay America/Creston America/Dawson America/Dawson_Creek America/Edmonton America/Fort_Nelson America/Glace_Bay America/Goose_Bay America/Halifax America/Inuvik America/Iqaluit America/Moncton America/Rankin_Inlet America/Regina America/Resolute America/St_Johns America/Swift_Current America/Toronto America/Vancouver America/Whitehorse America/Winnipeg
    cc Indian/Cocos
    cd Africa/Kinshasa Africa/Lubumbashi
    cf Africa/Bangui
    cg Africa/Brazzaville
    ch Europe/Zurich
    ci Africa/Abidjan
    ck Pacific/Rarotonga
    cl America/Coyhaique America/Punta_Arenas America/Santiago Pacific/Easter
    cm Africa/Douala
    cn Asia/Shanghai Asia/Urumqi
    co America/Bogota
    cr America/Costa_Rica
    cu America/Havana
    cv Atlantic/Cape_Verde
    cw America/Curacao
    cx Indian/Christmas
    cy Asia/Famagusta Asia/Nicosia
    cz Europe/Prague
    de Europe/Berlin Europe/Busingen
    dj Africa/Djibouti
    dk Europe/Copenhagen
    dm America/Dominica
    do America/Santo_Domingo
    dz Africa/Algiers
    ec America/Guayaquil Pacific/Galapagos
    ee Europe/Tallinn
    eg Africa/Cairo
    eh Africa/El_Aaiun
    er Africa/Asmara
    es Africa/Ceuta Atlantic/Canary Europe/Madrid
    et Africa/Addis_Ababa
    fi Europe/Helsinki
    fj Pacific/Fiji
    fk Atlantic/Stanley
    fm Pacific/Chuuk Pacific/Kosrae Pacific/Pohnpei
    fo Atlantic/Faeroe Atlantic/Faroe
    fr Europe/Paris
    ga Africa/Libreville
    gb Europe/London
    gd America/Grenada
    ge Asia/Tbilisi
    gf America/Cayenne
    gg Europe/Guernsey
    gh Africa/Accra
    gi Europe/Gibraltar
    gl America/Danmarkshavn America/Godthab America/Nuuk America/Scoresbysund America/Thule
    gm Africa/Banjul
    gn Africa/Conakry
    gp America/Guadeloupe
    gq Africa/Malabo
    gr Europe/Athens
    gs Atlantic/South_Georgia
    gt America/Guatemala
    gu Pacific/Guam
    gw Africa/Bissau
    gy America/Guyana
    hk Asia/Hong_Kong
    hn America/Tegucigalpa
    hr Europe/Zagreb
    ht America/Port-au-Prince
    hu Europe/Budapest
    id Asia/Jakarta Asia/Jayapura Asia/Makassar Asia/Pontianak
    ie Europe/Dublin
    il Asia/Jerusalem
    im Europe/Isle_of_Man
    in Asia/Calcutta Asia/Kolkata
    io Indian/Chagos
    iq Asia/Baghdad
    ir Asia/Tehran
    is Atlantic/Reykjavik
    it Europe/Rome
    je Europe/Jersey
    jm America/Jamaica
    jo Asia/Amman
    jp Asia/Tokyo
    ke Africa/Nairobi
    kg Asia/Bishkek
    kh Asia/Phnom_Penh
    ki Pacific/Kanton Pacific/Kiritimati Pacific/Tarawa
    km Indian/Comoro
    kn America/St_Kitts
    kp Asia/Pyongyang
    kr Asia/Seoul
    kw Asia/Kuwait
    ky America/Cayman
    kz Asia/Almaty Asia/Aqtau Asia/Aqtobe Asia/Atyrau Asia/Oral Asia/Qostanay Asia/Qyzylorda
    la Asia/Vientiane
    lb Asia/Beirut
    lc America/St_Lucia
    li Europe/Vaduz
    lk Asia/Colombo
    lr Africa/Monrovia
    ls Africa/Maseru
    lt Europe/Vilnius
    lu Europe/Luxembourg
    lv Europe/Riga
    ly Africa/Tripoli
    ma Africa/Casablanca
    mc Europe/Monaco
    md Europe/Chisinau
    me Europe/Podgorica
    mf America/Marigot
    mg Indian/Antananarivo
    mh Pacific/Kwajalein Pacific/Majuro
    mk Europe/Skopje
    ml Africa/Bamako
    mm Asia/Rangoon Asia/Yangon
    mn Asia/Hovd Asia/Ulaanbaatar
    mo Asia/Macau
    mp Pacific/Saipan
    mq America/Martinique
    mr Africa/Nouakchott
    ms America/Montserrat
    mt Europe/Malta
    mu Indian/Mauritius
    mv Indian/Maldives
    mw Africa/Blantyre
    mx America/Bahia_Banderas America/Cancun America/Chihuahua America/Ciudad_Juarez America/Hermosillo America/Matamoros America/Mazatlan America/Merida America/Mexico_City America/Monterrey America/Ojinaga America/Tijuana
    my Asia/Kuala_Lumpur Asia/Kuching
    mz Africa/Maputo
    na Africa/Windhoek
    nc Pacific/Noumea
    ne Africa/Niamey
    nf Pacific/Norfolk
    ng Africa/Lagos
    ni America/Managua
    nl Europe/Amsterdam
    no Europe/Oslo
    np Asia/Kathmandu Asia/Katmandu
    nr Pacific/Nauru
    nu Pacific/Niue
    nz Pacific/Auckland Pacific/Chatham
    om Asia/Muscat
    pa America/Panama
    pe America/Lima
    pf Pacific/Gambier Pacific/Marquesas Pacific/Tahiti
    pg Pacific/Bougainville Pacific/Port_Moresby
    ph Asia/Manila
    pk Asia/Karachi
    pl Europe/Warsaw
    pm America/Miquelon
    pn Pacific/Pitcairn
    pr America/Puerto_Rico
    ps Asia/Gaza Asia/Hebron
    pt Atlantic/Azores Atlantic/Madeira Europe/Lisbon
    pw Pacific/Palau
    py America/Asuncion
    qa Asia/Qatar
    re Indian/Reunion
    ro Europe/Bucharest
    rs Europe/Belgrade
    ru Asia/Anadyr Asia/Barnaul Asia/Chita Asia/Irkutsk Asia/Kamchatka Asia/Khandyga Asia/Krasnoyarsk Asia/Magadan Asia/Novokuznetsk Asia/Novosibirsk Asia/Omsk Asia/Sakhalin Asia/Srednekolymsk Asia/Tomsk Asia/Ust-Nera Asia/Vladivostok Asia/Yakutsk Asia/Yekaterinburg Europe/Astrakhan Europe/Kaliningrad Europe/Kirov Europe/Moscow Europe/Samara Europe/Saratov Europe/Ulyanovsk Europe/Volgograd
    rw Africa/Kigali
    sa Asia/Riyadh
    sb Pacific/Guadalcanal
    sc Indian/Mahe
    sd Africa/Khartoum
    se Europe/Stockholm
    sg Asia/Singapore
    sh Atlantic/St_Helena
    si Europe/Ljubljana
    sj Arctic/Longyearbyen
    sk Europe/Bratislava
    sl Africa/Freetown
    sm Europe/San_Marino
    sn Africa/Dakar
    so Africa/Mogadishu
    sr America/Paramaribo
    ss Africa/Juba
    st Africa/Sao_Tome
    sv America/El_Salvador
    sx America/Lower_Princes
    sy Asia/Damascus
    sz Africa/Mbabane
    tc America/Grand_Turk
    td Africa/Ndjamena
    tf Indian/Kerguelen
    tg Africa/Lome
    th Asia/Bangkok
    tj Asia/Dushanbe
    tk Pacific/Fakaofo
    tl Asia/Dili
    tm Asia/Ashgabat
    tn Africa/Tunis
    to Pacific/Tongatapu
    tr Europe/Istanbul
    tt America/Port_of_Spain
    tv Pacific/Funafuti
    tw Asia/Taipei
    tz Africa/Dar_es_Salaam
    ua Europe/Kiev Europe/Kyiv Europe/Simferopol
    ug Africa/Kampala
    um Pacific/Midway Pacific/Wake
    us America/Adak America/Anchorage America/Boise America/Chicago America/Denver America/Detroit America/Indiana/Indianapolis America/Indiana/Knox America/Indiana/Marengo America/Indiana/Petersburg America/Indiana/Tell_City America/Indiana/Vevay America/Indiana/Vincennes America/Indiana/Winamac America/Juneau America/Kentucky/Louisville America/Kentucky/Monticello America/Los_Angeles America/Menominee America/Metlakatla America/New_York America/Nome America/North_Dakota/Beulah America/North_Dakota/Center America/North_Dakota/New_Salem America/Phoenix America/Sitka America/Yakutat Pacific/Honolulu
    uy America/Montevideo
    uz Asia/Samarkand Asia/Tashkent
    va Europe/Vatican
    vc America/St_Vincent
    ve America/Caracas
    vg America/Tortola
    vi America/St_Thomas
    vn Asia/Ho_Chi_Minh Asia/Saigon
    vu Pacific/Efate
    wf Pacific/Wallis
    ws Pacific/Apia
    ye Asia/Aden
    yt Indian/Mayotte
    za Africa/Johannesburg
    zm Africa/Lusaka
    zw Africa/Harare
    """
}
