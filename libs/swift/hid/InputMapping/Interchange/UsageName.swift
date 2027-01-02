public import CoreGraphics
public import CoreHID
public import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct UsageName: Hashable, Sendable {
    public enum Page: String, CaseIterable, Sendable {
        case keyboard = "key_code"
        case consumer = "consumer_key_code"
        case vendorKeyboard = "apple_vendor_keyboard_key_code"
        case topCase = "apple_vendor_top_case_key_code"
        case desktop = "generic_desktop"
        case button = "pointing_button"

        public var code: UInt16 { Self.catalog[self]?.code ?? definition.code }

        public var names: [String: UsageName] { Self.catalog[self]?.names ?? [:] }

        private struct Catalog: Sendable {
            let code: UInt16
            let names: [String: UsageName]
            let canonical: [UInt16: String]
        }

        private static let catalog = Dictionary(
            uniqueKeysWithValues: allCases.map { page in
                let (code, entries) = page.definition
                let names = entries.map { ($0.0, UsageName(page: page, usage: $0.1)) }
                let canonical = Dictionary(entries.map { ($0.1, $0.0) }, uniquingKeysWith: { first, _ in first })
                let aliases = page == .keyboard ? otherPages : []
                return (page, Catalog(code: code, names: Dictionary(names + aliases, uniquingKeysWith: { _, last in last }), canonical: canonical))
            })

        fileprivate func name(of usage: UInt16) -> String? { Self.catalog[self]?.canonical[usage].flatMap { names[$0] == UsageName(page: self, usage: usage) ? $0 : nil } }

        private static let otherPages: [(String, UsageName)] = [
            ("mute", UsageName(page: .consumer, usage: 226)), ("volume_decrement", UsageName(page: .consumer, usage: 234)), ("volume_increment", UsageName(page: .consumer, usage: 233)),
            ("display_brightness_decrement", UsageName(page: .consumer, usage: 112)), ("display_brightness_increment", UsageName(page: .consumer, usage: 111)),
            ("eject", UsageName(page: .consumer, usage: 184)), ("fastforward", UsageName(page: .consumer, usage: 179)), ("play_or_pause", UsageName(page: .consumer, usage: 205)),
            ("rewind", UsageName(page: .consumer, usage: 180)), ("vk_consumer_brightness_down", UsageName(page: .consumer, usage: 112)),
            ("vk_consumer_brightness_up", UsageName(page: .consumer, usage: 111)), ("vk_consumer_next", UsageName(page: .consumer, usage: 179)),
            ("vk_consumer_play", UsageName(page: .consumer, usage: 205)), ("vk_consumer_previous", UsageName(page: .consumer, usage: 180)),
            ("apple_display_brightness_decrement", UsageName(page: .vendorKeyboard, usage: 33)), ("apple_display_brightness_increment", UsageName(page: .vendorKeyboard, usage: 32)),
            ("dashboard", UsageName(page: .vendorKeyboard, usage: 2)), ("launchpad", UsageName(page: .vendorKeyboard, usage: 4)), ("mission_control", UsageName(page: .vendorKeyboard, usage: 16)),
            ("vk_dashboard", UsageName(page: .vendorKeyboard, usage: 2)), ("vk_launchpad", UsageName(page: .vendorKeyboard, usage: 4)),
            ("vk_mission_control", UsageName(page: .vendorKeyboard, usage: 16)), ("apple_top_case_display_brightness_decrement", UsageName(page: .topCase, usage: 5)),
            ("apple_top_case_display_brightness_increment", UsageName(page: .topCase, usage: 4)), ("fn", UsageName(page: .topCase, usage: 3)),
            ("illumination_decrement", UsageName(page: .topCase, usage: 9)), ("illumination_increment", UsageName(page: .topCase, usage: 8)),
            ("vk_consumer_illumination_down", UsageName(page: .topCase, usage: 9)), ("vk_consumer_illumination_up", UsageName(page: .topCase, usage: 8))
        ]

        private var definition: (code: UInt16, names: [(String, UInt16)]) {
            switch self {
            case .keyboard:
                (
                    0x7,
                    [
                        ("left_option", 226), ("left_command", 227), ("right_option", 230), ("right_command", 231), ("japanese_eisuu", 145), ("japanese_kana", 144), ("japanese_pc_nfer", 139),
                        ("japanese_pc_xfer", 138), ("japanese_pc_katakana", 136), ("vk_none", 0), ("a", 4), ("b", 5), ("c", 6), ("d", 7), ("e", 8), ("f", 9), ("g", 10), ("h", 11), ("i", 12),
                        ("j", 13), ("k", 14), ("l", 15), ("m", 16), ("n", 17), ("o", 18), ("p", 19), ("q", 20), ("r", 21), ("s", 22), ("t", 23), ("u", 24), ("v", 25), ("w", 26), ("x", 27), ("y", 28),
                        ("z", 29), ("1", 30), ("2", 31), ("3", 32), ("4", 33), ("5", 34), ("6", 35), ("7", 36), ("8", 37), ("9", 38), ("0", 39), ("return_or_enter", 40), ("escape", 41),
                        ("delete_or_backspace", 42), ("tab", 43), ("spacebar", 44), ("hyphen", 45), ("equal_sign", 46), ("open_bracket", 47), ("close_bracket", 48), ("backslash", 49),
                        ("non_us_pound", 50), ("semicolon", 51), ("quote", 52), ("grave_accent_and_tilde", 53), ("comma", 54), ("period", 55), ("slash", 56), ("caps_lock", 57), ("f1", 58), ("f2", 59),
                        ("f3", 60), ("f4", 61), ("f5", 62), ("f6", 63), ("f7", 64), ("f8", 65), ("f9", 66), ("f10", 67), ("f11", 68), ("f12", 69), ("print_screen", 70), ("scroll_lock", 71),
                        ("pause", 72), ("insert", 73), ("home", 74), ("page_up", 75), ("delete_forward", 76), ("end", 77), ("page_down", 78), ("right_arrow", 79), ("left_arrow", 80),
                        ("down_arrow", 81), ("up_arrow", 82), ("keypad_num_lock", 83), ("keypad_slash", 84), ("keypad_asterisk", 85), ("keypad_hyphen", 86), ("keypad_plus", 87), ("keypad_enter", 88),
                        ("keypad_1", 89), ("keypad_2", 90), ("keypad_3", 91), ("keypad_4", 92), ("keypad_5", 93), ("keypad_6", 94), ("keypad_7", 95), ("keypad_8", 96), ("keypad_9", 97),
                        ("keypad_0", 98), ("keypad_period", 99), ("non_us_backslash", 100), ("application", 101), ("power", 102), ("keypad_equal_sign", 103), ("f13", 104), ("f14", 105), ("f15", 106),
                        ("f16", 107), ("f17", 108), ("f18", 109), ("f19", 110), ("f20", 111), ("f21", 112), ("f22", 113), ("f23", 114), ("f24", 115), ("execute", 116), ("help", 117), ("menu", 118),
                        ("select", 119), ("stop", 120), ("again", 121), ("undo", 122), ("cut", 123), ("copy", 124), ("paste", 125), ("find", 126), ("mute", 127), ("volume_down", 129),
                        ("volume_up", 128), ("locking_caps_lock", 130), ("locking_num_lock", 131), ("locking_scroll_lock", 132), ("keypad_comma", 133), ("keypad_equal_sign_as400", 134),
                        ("international1", 135), ("international2", 136), ("international3", 137), ("international4", 138), ("international5", 139), ("international6", 140), ("international7", 141),
                        ("international8", 142), ("international9", 143), ("lang1", 144), ("lang2", 145), ("lang3", 146), ("lang4", 147), ("lang5", 148), ("lang6", 149), ("lang7", 150),
                        ("lang8", 151), ("lang9", 152), ("alternate_erase", 153), ("sys_req_or_attention", 154), ("cancel", 155), ("clear", 156), ("prior", 157), ("return", 158), ("separator", 159),
                        ("out", 160), ("oper", 161), ("clear_or_again", 162), ("cr_sel_or_props", 163), ("ex_sel", 164), ("left_control", 224), ("left_shift", 225), ("left_alt", 226),
                        ("left_gui", 227), ("right_control", 228), ("right_shift", 229), ("right_alt", 230), ("right_gui", 231)
                    ]
                )
            case .consumer:
                (
                    0xC,
                    [
                        ("dictation", 207), ("microphone", 4), ("power", 48), ("menu", 64), ("menu_pick", 65), ("menu_up", 66), ("menu_down", 67), ("menu_left", 68), ("menu_right", 69),
                        ("menu_escape", 70), ("menu_value_increase", 71), ("menu_value_decrease", 72), ("data_on_screen", 96), ("closed_caption", 97), ("closed_caption_select", 98), ("vcr_or_tv", 99),
                        ("broadcast_mode", 100), ("snapshot", 101), ("still", 102), ("picture_in_picture_toggle", 103), ("picture_in_picture_swap", 104), ("red_menu_button", 105),
                        ("green_menu_button", 106), ("blue_menu_button", 107), ("yellow_menu_button", 108), ("aspect", 109), ("three_dimensional_mode_select", 110),
                        ("display_brightness_increment", 111), ("display_brightness_decrement", 112), ("selection", 128), ("fast_forward", 179), ("rewind", 180), ("scan_next_track", 181),
                        ("scan_previous_track", 182), ("stop", 183), ("eject", 184), ("play_or_pause", 205), ("voice_command", 207), ("mute", 226), ("bass_boost", 229), ("loudness", 231),
                        ("volume_increment", 233), ("volume_decrement", 234), ("bass_increment", 338), ("bass_decrement", 339), ("al_consumer_control_configuration", 387), ("al_word_processor", 388),
                        ("al_text_editor", 389), ("al_spreadsheet", 390), ("al_graphics_editor", 391), ("al_presentation_app", 392), ("al_database_app", 393), ("al_email_reader", 394),
                        ("al_newsreader", 395), ("al_voicemail", 396), ("al_contacts_or_address_book", 397), ("al_Calendar_Or_Schedule", 398), ("al_task_or_project_manager", 399),
                        ("al_log_or_journal_or_timecard", 400), ("al_checkbook_or_finance", 401), ("al_calculator", 402), ("al_a_or_v_capture_or_playback", 403), ("al_local_machine_browser", 404),
                        ("al_lan_or_wan_browser", 405), ("al_internet_browser", 406), ("al_remote_networking_or_isp_connect", 407), ("al_network_conference", 408), ("al_network_chat", 409),
                        ("al_telephony_or_dialer", 410), ("al_logon", 411), ("al_logoff", 412), ("al_logon_or_logoff", 413), ("al_terminal_lock_or_screensaver", 414), ("al_control_panel", 415),
                        ("al_command_line_processor_or_run", 416), ("al_process_or_task_manager", 417), ("al_select_task_or_application", 418), ("al_next_task_or_application", 419),
                        ("al_previous_task_or_application", 420), ("al_preemptive_halt_task_or_application", 421), ("al_integrated_help_center", 422), ("al_documents", 423), ("al_thesaurus", 424),
                        ("al_dictionary", 425), ("al_desktop", 426), ("al_spell_check", 427), ("al_grammer_check", 428), ("al_wireless_status", 429), ("al_keyboard_layout", 430),
                        ("al_virus_protection", 431), ("al_encryption", 432), ("al_screen_saver", 433), ("al_alarms", 434), ("al_clock", 435), ("al_file_browser", 436), ("al_power_status", 437),
                        ("al_image_browser", 438), ("al_audio_browser", 439), ("al_movie_browser", 440), ("al_digital_rights_manager", 441), ("al_digital_wallet", 442), ("al_instant_messaging", 444),
                        ("al_oem_feature_browser", 445), ("al_oem_help", 446), ("al_online_community", 447), ("al_entertainment_content_browser", 448), ("al_online_shopping_browswer", 449),
                        ("al_smart_card_information_or_help", 450), ("al_market_monitor_or_finance_browser", 451), ("al_customized_corporate_news_browser", 452), ("al_online_activity_browswer", 453),
                        ("al_research_or_search_browswer", 454), ("al_audio_player", 455), ("al_message_status", 456), ("al_contact_sync", 457), ("al_navigation", 458),
                        ("al_contextaware_desktop_assistant", 459), ("ac_search", 545), ("ac_home", 547), ("ac_back", 548), ("ac_forward", 549), ("ac_refresh", 551), ("ac_bookmarks", 554),
                        ("ac_zoom_in", 557), ("ac_zoom_out", 558), ("ac_keyboard_layout_select", 669), ("ac_desktop_show_all_windows", 671), ("ac_soft_key_left", 672),
                        ("ac_desktop_show_all_applications", 674), ("fastforward", 179)
                    ]
                )
            case .vendorKeyboard:
                (
                    0xFF01,
                    [
                        ("mission_control", 16), ("spotlight", 1), ("dashboard", 2), ("function", 3), ("launchpad", 4), ("expose_all", 16), ("expose_desktop", 17), ("brightness_up", 32),
                        ("brightness_down", 33), ("language", 48)
                    ]
                )
            case .topCase: (0xFF, [("keyboard_fn", 3), ("brightness_up", 4), ("brightness_down", 5), ("video_mirror", 6), ("illumination_toggle", 7), ("illumination_up", 8), ("illumination_down", 9)])
            case .desktop:
                (
                    0x1,
                    [
                        ("system_power_down", 129), ("system_sleep", 130), ("system_wake_up", 131), ("system_app_menu", 134), ("dpad_up", 144), ("dpad_down", 145), ("dpad_right", 146),
                        ("dpad_left", 147), ("do_not_disturb", 155)
                    ]
                )
            case .button: (0x09, (1...255).map { ("button\($0)", UInt16($0)) })
            }
        }
    }

    public let page: Page
    public let usage: UInt16
    public var name: String? { page.name(of: usage) }
    public var hid: HIDUsage { HIDUsage(page: page.code, usage: usage) }

    public init?(_ hid: HIDUsage) {
        switch (Page.allCases.first { $0.code == hid.page }, hid.usage) {
        case (let page?, let usage?): self.init(page: page, usage: usage)
        default: return nil
        }
    }

    public enum Flag: Codable, Hashable, Sendable {
        case any
        case capsLock
        case modifier(Modifier, Modifier.Side)

        public static let names = Dictionary(uniqueKeysWithValues: entries)
        private static let spellings = Dictionary(entries.map { ($0.1, $0.0) }, uniquingKeysWith: { first, _ in first })
        private static let entries: [(String, Self)] = [
            ("any", .any), ("caps_lock", .capsLock), ("fn", .modifier(.function, .any)), ("command", .modifier(.command, .any)), ("control", .modifier(.control, .any)),
            ("option", .modifier(.option, .any)), ("shift", .modifier(.shift, .any)), ("left_command", .modifier(.command, .left)), ("left_control", .modifier(.control, .left)),
            ("left_option", .modifier(.option, .left)), ("left_shift", .modifier(.shift, .left)), ("right_command", .modifier(.command, .right)), ("right_control", .modifier(.control, .right)),
            ("right_option", .modifier(.option, .right)), ("right_shift", .modifier(.shift, .right)), ("left_gui", .modifier(.command, .left)), ("right_gui", .modifier(.command, .right)),
            ("left_alt", .modifier(.option, .left)), ("right_alt", .modifier(.option, .right))
        ]

        public var name: String? { Self.spellings[self] }

        public var flags: CGEventFlags {
            switch self {
            case .any: []
            case .capsLock: .maskAlphaShift
            case .modifier(let family, let side): family.flags(on: side) ?? family.flag
            }
        }

        var destination: Self {
            switch self {
            case .modifier(let family, .any) where family.rightUsage != nil: .modifier(family, .left)
            default: self
            }
        }

        static func matching(_ flags: CGEventFlags) -> [Self] {
            let known: Set<Self> = Set(entries.map { entry in entry.1 })
            let sides: Set<Self> = known.filter { flag in
                switch flag {
                case .modifier(_, .left), .modifier(_, .right), .capsLock: flags.isSuperset(of: flag.flags)
                case .modifier(_, .any), .any: false
                }
            }
            let rest: CGEventFlags = flags.subtracting(CGEventFlags(sides.map { side in side.flags }))
            let families: [Self] = Modifier.allCases.filter { family in rest.contains(family.flag) }.map { family in Self.modifier(family, .any) }
            return Array(sides) + families
        }
    }
}
