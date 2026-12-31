import Foundation
import KittermDaemon

/// Where an installed skill file stands against this binary: `current` (the
/// bytes this binary writes for the agent), `behind` (a text that kitterm
/// wrote before, so `kitterm skills update` rewrites it), `edited` (any
/// other bytes, or a symlink: nothing rewrites it but `skills install`), or
/// `missing`.
enum SkillState: String {
    case current, behind, edited, missing
}

/// The SHA-256 of every text that kitterm ever wrote for an installed skill
/// file, by its path under the skills directory. `kitterm skills check` and
/// `kitterm skills update` read it, as `project init --refresh` reads
/// `GoalsTemplates.loopHistory`.
///
/// When a rendered variant or a support file changes, add the new hash to
/// `sinceVariants` and remove none: an old hash is what lets an upgrade
/// rewrite a copy that a release shipped. `SkillHistoryTests` fails when a
/// current text is absent, and, in a checkout with the release tags, when
/// a text of any tag is absent.
enum SkillHistory {
    /// v0.19.0 to v0.56.0 installed the source file itself, one text for
    /// every agent: the hash of `examples/foreman/<name>.md` at each tag
    /// that changed it, oldest first, with the first tag that shipped it.
    static let beforeVariants: [String: [String]] = [
        "foreman-loop/SKILL.md": [
            "10b0e29f61e192fa42a4117616738d32d524086652028d3e5f9fa4f550283178",  // v0.19.0
            "a2cae393062d2d438336757b7480b18931e1cf4d73057f87954e397f297d07a1",  // v0.20.0
            "b5da6d75f97aeeca7fa0cd90382ad2ae0e3e0481509a99cb039a16a9463f8c22",  // v0.21.0
            "484296089bf54b2ef3d4625215d990cf8a9cc93d72aee73bacecd5a89283c9fa",  // v0.21.2
            "26aa616ce60e4729a76a8d4c5632320a99bf96195da93c87dda8e3f09e9d876d",  // v0.22.0
            "cb0b5b0d9d6247f995c68e507ea05e7de1510305fa1ab3fe9900cc18bc3f1cf9",  // v0.23.0
            "0fe53379dab63a56c4a7f24325f7641900c128a78b8c4d87224ae70d162a2fbc",  // v0.24.0
            "699fcd00614f401163b12fd879dbbbf9cc512795f3242ff8a7edef0970e60048",  // v0.27.0
            "6f27c66be9cb4450288a82d6e5f91b762c89da1cd2f3105637cd85e0126da264",  // v0.28.0
            "777d068f50121d7f25a4be5321cd01af8421d1e1c8d5a3b2ce580049e15b1f76",  // v0.29.0
            "63a6aefa6a07b9dec8d90a45d00f5cd91620e84f9373b48b46052e3c18834e38",  // v0.31.1
            "e0d31700a0ebaad35311c0fc4f6432055f76872abaf8272f8cef8c96403419bb",  // v0.31.5
            "4b62681a58f21c1c58025dade52b661e1e0720cef16fc95ec216ed7b00241dbc",  // v0.34.0
            "5c76712af7495f7cc042ee860136d160be403d3427250e2ba12ae0ed88e47cd4",  // v0.35.0
            "b9d614dafc7d9368a1d3b1e24fd7cd4665935e56ce95aecd62c80fab08adaeac",  // v0.35.1
            "1af688ed49b255721a169328bf58ec6ab39557fd872da1be9751bff388e0c775",  // v0.36.0
            "45ba8a71111e3468de0a9e99965e714be1b744a33f2061d7b377c04725a0db89",  // v0.36.2
            "499c7b5e9f7608044efb8063f5715fe7ad1cba2bc3d18ad2ee3902610cd54a5d",  // v0.38.0
            "f4b0a9d1567d91885f184a17e4e130c407f3783ee6397c96db068b8318bf40e2",  // v0.40.1
            "b38254b3571e25f23bcc21f55d9bc06a100eb82992095dc152ef2ae17931dbfe",  // v0.49.0
            "ce9ac8663f4231e57751b1c33129dc22658f5c3b1361359cebfb8c6e7d6fea78",  // v0.50.0
            "9cd390d4be0b70ab915d4f9da3008c493365e8ba3b0e055ff697acb4002158e9",  // v0.53.0
            "3858abfd2f5184a62c987f6238159a6a9ac34671e2b8d6d3ebdb24248007f4c0",  // v0.54.0
            "5159fe41c9072ab183246548ffffeda24a63780e2fa1c640458b1c9dd68f72a2",  // v0.55.0
        ],
        "review-crew/SKILL.md": [
            "2055da7bbb142d34a3773e8b5ab6183c6124f4730f26e4966f91dd788e80aeb1",  // v0.19.0
            "6d94290a6b657931eb3a6b8ffe0bd571a3c6a15bd3d7c79f7a61c7047b8d0767",  // v0.20.0
            "279eaa7543f07160ca07f5ea5349bdf4a717a041d31acd6a5162d2631c377492",  // v0.21.0
            "fc8b45f39d3c7ed10e2cf7b7ca8c35f8a2309db64137262470936182679c302e",  // v0.21.2
            "d8e94394c1960e21366cffc38ef3da9fceb297230f716f8bffff24bf29b7a86a",  // v0.22.0
            "86a52abee033b8153d2b33050aecc87d4c3ecb8539478c94a2cddf4759d47397",  // v0.23.0
            "0de66f9dfd8e28fef711744b71488c39745f403f2859361c8e419106a8fb9d6b",  // v0.24.0
            "6be6d9cf0315fb4b3b092c96f94f38ef576417efac73d1fc77327de9aad153a1",  // v0.27.0
            "67a35cece26141374091a7224b4954d19e8a711f4df9aca804576c5da24d8335",  // v0.38.0
            "e910849031dbdb268aa029768d7ae46d21c30b1d7547918274ec8abea5dd1a27",  // v0.40.1
            "5b171cd1e0c741889442bf408cebe7cf1fad70443ba8da2a325e205b05344d3e",  // v0.50.0
            "9e17fd3b2d9bebe5738f287d7ce55303ca9560b20f20928a0b44b85204c427b5",  // v0.54.0
            "525c03e8380e5c87b842b6af51c63ec4930743a9105e682b810b7046dd3a542a",  // v0.55.0
        ],
        "triage/SKILL.md": [
            "a950e45652f880ae45becef761a1070d672eb2b4a696e4238fe70c9210faf2b1",  // v0.19.0
            "4a67df567206b5b57a5818f9a6b92a11fa7075058edaeacc9254517aded5af92",  // v0.20.0
            "4c677b407c70233b34f6802ad0639686e2bbde4aac8f9e7f38b8e2094e6f392d",  // v0.21.0
            "705ae95201e528885008031edf567059ed3de84eafec3f1b7e45cac9e4f01077",  // v0.21.2
            "eab3957747d680963909c729be7ae2a694c355d000eaba9ff6b84ac67d3c2c1a",  // v0.23.0
            "0751c3a7b17e6e265468680cd14dbb224d78ee3ead69df37d460f862d4727a12",  // v0.24.0
            "ec1adde590fdee0d0da9ef1e52e7441930cf323aae81a950829cc854b7630e7d",  // v0.27.0
            "d4067b8610f0c4d51e3556a1bcad646c16d74e107cd630a2a1dd10cb61acf0e8",  // v0.38.0
            "6f06a5c2ef9e8a7d261b16ab950a0f7d9f17db955fec5f7a3e60097253913f0f",  // v0.40.1
            "beba1b1bb95c55211c4fff2f7b16c2d2757caa9a4157d143cebca958f00b8531",  // v0.50.0
            "266e18b9fbbeef770018930ff32a4e6f4471e193dd5074ca0d935b272037602c",  // v0.54.0
            "094cfa5b36dc54e3771d9a41123003ae56fc15dfc55d56af56babf9a25767ee3",  // v0.55.0
        ],
    ]

    /// Every text since a skill has a variant per agent: the three variants
    /// of each skill, and each support file, newest first.
    static let sinceVariants: [String: [String]] = [
        "foreman-loop/SKILL.md": [
            "21967ac8bca4b04e580440d2fd267c15b39847c8f15694f9f47ee43f83cf0fee",  // agy
            "ea84909ea6988c941af9a1bcf24f3f60d51e39b07ceab51d1f5600c7b0c2c866",  // gemini
            "c11a033fddb7f147fadb7d64b834adfb8d53e9421156d78658a1d84a0c23dfdf",  // claude
            "8946785b45bccfd9ff2a00b3a15ed6bdb70abf0752f9d6b6d3b7c0527d09be73",  // claude, reads SKILL.md after the reload
            "c471cfb6071f1851922150fb91f82f03163d0464fce7d6b8f097e12b502f5db4",  // agy, names no model
            "0c99c4da4826c520e994618f618f071bff71ae3f556d468e187e624906336cec",  // gemini, names no model
            "23a4ee8729c9ad3cd0fb8d7db1745f6bdd19f310f9b5a2cc4689c72e747aa37d",  // claude, names no model
        ],
        "review-crew/SKILL.md": [
            "3b6fb2133a070a4bd943160154c77c46fa92935cc4ab6f669f6e48c660a714e1",  // agy
            "d142d06db2e74c23535a408f7db92c667255114ae74d610a8fa663c26319ef90",  // gemini
            "13ec1aacdfab4c00ad4128bc7be830e1938ca3f4c46f35cbcbd8173a867b9881",  // claude
            "c6ac17dd1b5351525345760b3b40a41a1ffe523a11f42fa86855b6bd3b8a7192",  // agy, names no model
            "cbf0da375e13c9e5354f70b48950acd8eb7ee791406be08f872d1b00783d07cb",  // gemini, names no model
            "6b5c4a0619242b1f3ea5b7da22d65a21fa23b8fffd53a42ba4f3ffd5047f7571",  // claude, names no model
        ],
        "triage/SKILL.md": [
            "8459e964dc2a544a99f4e6b144c0ef904b8cb71a2503734d25f31fd176eea319",  // agy
            "b6d5fb9357d1bbf212dcd6f9321af8b93d89c70afc14341cdb39111907fd278f",  // gemini
            "9af0ee4040794533d68a030a5546feaa5d81d7ab79f2563b2df123052a032f64",  // claude
            "484bbfbf409354eaadd50ffc1ffc4a906a04a7a03a56ce7541139f8354aea11d",  // agy, names no model
            "e30b1f55fdc13016200c979d5c0f9c75269a7c6d40fa58eaa1b3ad92530f9805",  // gemini, names no model
            "beaa97a4be68e121b1b48929b4e66bd38e32d67e4cdcadd1847215959fa39bc8",  // claude, names no model
        ],
        "foreman-loop/crew-settings.json": [
            "93fe2ce85b2a5bde474a77ddac1f4977bcea7ecd1bdd6df56f9672f8e2366f37"
        ],
        "foreman-loop/crew-policy.toml": [
            "972d562641fa9044c90ecc2a5148e30300fc8a042bf6400bc635b133ec636528"
        ],
    ]

    /// Every known hash of each installed path.
    static let hashes: [String: Set<String>] = beforeVariants.merging(sinceVariants) { $0 + $1 }.mapValues(Set.init)

    static func hash(_ data: Data) -> String {
        TokenStore.hash(String(decoding: data, as: UTF8.self))
    }

    /// Compare a file's bytes, nil when the file is absent, with the text
    /// this binary writes (`expected`) and with the known hashes of its path.
    static func state(of data: Data?, expected: String, known: Set<String>) -> SkillState {
        guard let data else { return .missing }
        if data == Data(expected.utf8) { return .current }
        return known.contains(hash(data)) ? .behind : .edited
    }
}
