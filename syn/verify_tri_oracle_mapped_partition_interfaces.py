"""Verify and repair only the 50 original Verilator v5.048 interfaces from run 08.

prepare_header() consumes the original split mapping's port declarations and
native .sv/.cpp. It returns (corrected .sv bytes, evidence). prepare() also
authenticates the full mapped module. Neither entry point writes any file.
"""
from collections import Counter
import hashlib
import re

NAME = r"[a-zA-Z_][a-zA-Z0-9_]*"
FIELD = NAME + r"(?:\[\w+\])+"
RANGE = r"(?:\[\s*(\d+)\s*:\s*(\d+)\s*\]\s*)?"
BARE = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|(?<![\w$\\])'
                  + FIELD + r"[\w$]*", re.S)
PRIVATE = ("_combo__V", "_seq__V", "_tmp__V")
SPECIAL = {
    "check_hash": ("void", "int protectlib_hash__V", "int protectlib_hash__V"),
    "create": ("chandle", "string scope__V", "const char* scopep__V"),
    "final": ("void", "chandle handle__V", "void* vhandlep__V"),
}
RETURNS = {"chandle": "void*", "void": "void", "longint": "long long"}


def require(condition, error):
    if not condition:
        raise ValueError(error)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def mapped_header(name, source):
    """Retain the exact split Genus header and every external pin declaration."""
    header, marker, _ = source.partition(b"\n  wire ")
    require(marker and name.encode("ascii") in header, f"Missing mapped header for {name}")
    return header


def original_interface(name, header):
    signature = re.match(r"\s*module\s+" + re.escape(name) + r"\s*\(([^;]*)\)\s*;", header)
    require(signature, f"Invalid mapped signature for {name}")

    def original(token):
        text = token.strip()
        if re.fullmatch(NAME, text):
            return text
        require(re.fullmatch(r"\s*\\(" + FIELD + r")\s+", token),
                f"Invalid mapped escaped identifier {text!r}")
        return text[1:]

    ordered = [original(word) for word in signature[1].split(",")]
    pins = {}
    for stmt in header[signature.end():].split(";")[:-1]:
        decl = re.fullmatch(r"\s*(input|output)\s+" + RANGE + "(.*)", stmt, re.S)
        require(decl, "Malformed mapped port declaration " + stmt[:80])
        direction, high, low, group = decl.groups()
        for token in group.split(","):
            pin = original(token)
            require(pin not in pins, "Duplicate mapped pin " + pin)
            pins[pin] = direction, (int(high), int(low)) if high is not None else None
    require(header.endswith(";") and len(ordered) == len(pins) and set(ordered) == set(pins),
            f"Incomplete mapped declaration in {name}")
    return {p: pins[p] for p in ordered}


def ansi_port(decl, escaped):
    # Whitespace ends a SystemVerilog escaped identifier and is significant
    # before the comma/closing parenthesis. Keep trailing whitespace here.
    ident = NAME + r"|\\" + FIELD if escaped else NAME + "|" + FIELD
    match = re.fullmatch(r"\s*(input|output)\s+logic\s+" + RANGE + "(" + ident + r")\s*", decl)
    require(match, "Malformed protected port " + decl.strip()[:80])
    direction, high, low, pin = match.groups()
    if pin.startswith("\\"):
        require(decl[-1].isspace(), "Unterminated escaped identifier " + pin)
    return pin.lstrip("\\"), (direction, (int(high), int(low)) if high is not None else None)


def check_header(name, sv, pins, escaped):
    matches = re.findall(r"^module\s+" + re.escape(name) + r"\s*\((.*?)\);", sv, re.M | re.S)
    require(len(matches) == 1, "Missing or duplicate wrapper header for " + name)
    decls = [ansi_port(item, escaped) for item in matches[0].split(",")]
    require(decls == list(pins.items()), "Wrapper pin name, range, direction or order differs in " + name)


def collect_functions(matches):
    return {fn: (ret, args.split(",")) for ret, fn, args in matches}


def check_linkage(name, sv, cpp, pins, escaped):
    prefix = re.escape(name + "_protectlib_")
    imports = re.findall(r'import "DPI-C" function (\w+) ' + prefix + r"(\w+)\s*\((.*?)\);", sv, re.S)
    exports = re.findall(r"^    (void\*?|long long) " + prefix + r"(\w+)\s*\(([^()]*)\)\s*\{", cpp, re.M)
    im, ex = collect_functions(imports), collect_functions(exports)
    required = SPECIAL.keys() | {"combo_update", "combo_ignore"}
    sequential = "seq_update" in im
    if sequential:
        required.add("seq_update")
    require(len(imports) == len(exports) == len(required) and im.keys() == ex.keys() == required,
            "Incomplete or duplicate protected functions in " + name)
    counts, groups = {}, {}
    for fn in sorted(required):
        ret, vargs = im[fn]
        cret, raw = ex[fn]
        cargs = [" ".join(i.split()) for i in raw]
        require(len(vargs) == len(cargs), f"C argument count differs for {name}.{fn}")
        counts[fn] = len(vargs)
        if fn in SPECIAL:
            svret, svarg, carg = SPECIAL[fn]
            require((ret, cret, [s.strip() for s in vargs], cargs) ==
                    (svret, RETURNS[svret], [svarg], [carg]), f"Wrong control signature at {name}.{fn}")
            continue
        expected_return = "void" if fn == "combo_ignore" else "longint"
        require(ret == expected_return and cret == RETURNS[ret] and vargs[0].strip() == "chandle handle__V"
                and cargs[0] == "void* vhandlep__V", f"Wrong return type or instance handle at {name}.{fn}")
        ordered = []
        for decl, actual in zip(vargs[1:], cargs[1:]):
            pin, shape = ansi_port(decl, escaped)
            require(pin in pins and pins[pin] == shape, f"Incompatible DPI pin {pin} in {name}.{fn}")
            direction, bounds = shape
            if bounds is None:
                kind = "svLogic" if direction == "input" else "svLogic*"
            else:
                kind = "const svLogicVecVal*" if direction == "input" else "svLogicVecVal*"
            encoded = pin.replace("__", "___05F").replace("[", "__05b").replace("]", "__05d")
            require(actual == kind + " " + encoded,
                    f"C argument name, order or type differs for {name}.{fn}.{pin}: {actual}")
            ordered.append(pin)
        subset = set(ordered)
        require(ordered == [p for p in pins if p in subset], f"DPI pin order or repetition in {name}.{fn}")
        groups[fn] = subset

        # Check positional arguments at the actual HDL call as well as the declaration.
        # The clockless wrapper declares combo_ignore for C linkage but never calls it.
        if not sequential and fn == "combo_ignore":
            continue
        expr = r"^\s*(?:last_(?:seq|combo)_seqnum__V\s*<?=\s*)?" + prefix
        calls = re.findall(expr + re.escape(fn) + r"\s*\(([^()]*)\);", sv, re.M)
        require(len(calls) == 1, f"Missing or duplicate positional call to {name}.{fn}")
        actuals = [arg.strip().lstrip("\\") for arg in calls[0].split(",")]
        suffix = "_tmp__V" if fn == "seq_update" else "_combo__V"
        expected = ["handle__V"] + [p + suffix if pins[p][0] == "output" else p for p in ordered]
        require(actuals == expected, f"Wrapper call arguments differ for {name}.{fn}")
    outputs = {p for p in pins if pins[p][0] == "output"}
    combo = groups["combo_update"]
    require(groups["combo_ignore"] == combo - outputs, f"DPI combo inputs differ in {name}")
    if sequential:
        seq = groups["seq_update"]
        require(seq | combo == set(pins) and seq & combo == outputs,
                f"DPI clocked callbacks omit, misclassify or duplicate pins in {name}")
    else:
        require(set(pins) == combo, f"DPI combinational callback omits pins in {name}")
    svhash = re.findall(r"localparam int protectlib_hash__V = 32'd(\d+);", sv)
    chash = re.findall(r"const int expected_hash__V = (\d+)U;", cpp)
    require(len(svhash) == 1 and chash == svhash, "SV/C++ compatibility hash differs in " + name)
    return sequential, int(svhash[0]), counts


def escape_wrapper(text, pins, sequential):
    escaped = {p for p in pins if "[" in p}
    private = {p + suffix for p in escaped if pins[p][0] == "output"
               for suffix in (PRIVATE if sequential else PRIVATE[:1])}
    allowed = escaped | private
    require(not pins.keys() & private and "\\" not in text, "Unexpected native escapes or private pin collision")
    counts = Counter()

    def replace(match):
        token = match[0]
        if token.startswith(("/", '"')):
            return token
        require(token in allowed, "Unknown bracket expression in wrapper " + token)
        counts[token] += 1
        return "\\" + token + " "

    fixed = BARE.sub(replace, text)
    require(counts.keys() == allowed and all(counts[p] == 3 for p in private),
            "Unrecognized protected private pin use")
    reverse = re.sub(r"\\(\S+) ", lambda m: m[1] if m[1] in allowed else m[0], fixed)
    require(text == reverse, "Reversing escaped names must restore native wrapper exactly")
    return fixed, sum(counts.values())


def prepare_header(name, header, wrapper, cpp):
    require(name in BINDINGS, "Unknown run 08 block " + name)
    pins = original_interface(name, header.decode("ascii"))
    sv, glue = wrapper.decode("ascii"), cpp.decode("ascii")
    check_header(name, sv, pins, escaped=False)
    sequential, libhash, counts = check_linkage(name, sv, glue, pins, escaped=False)
    fixed, occurrences = escape_wrapper(sv, pins, sequential)
    if occurrences:
        check_header(name, fixed, pins, escaped=True)
        check_linkage(name, fixed, glue, pins, escaped=True)
    hd, wd, cd = (sha(blob) for blob in (header, wrapper, cpp))
    require(sha(bytes.fromhex(hd + wd + cd)) == BINDINGS[name][1], "Run 08 interface digest differs in " + name)
    result = fixed.encode("ascii")
    return result, dict(module=name, pins=len(pins), escaped_pins=sum("[" in p for p in pins),
                        mapped_header_sha256=hd, original_wrapper_sha256=wd, library_glue_sha256=cd,
                        fixed_sha256=sha(result), dpi_argument_counts=counts, protectlib_hash=libhash,
                        sequential=sequential, repaired_occurrences=occurrences)


def prepare(name, source, wrapper, cpp):
    require(name in BINDINGS, "Unknown run 08 block " + name)
    ref = sha(source)
    require(ref == BINDINGS[name][0], "Full mapped source digest differs in " + name)
    result, receipt = prepare_header(name, mapped_header(name, source), wrapper, cpp)
    receipt["mapped_source_sha256"] = ref
    return result, receipt


# Frozen inventory: full original mapped source hash, then SHA-256 over the
# concatenated binary digests of its original header, native .sv and native .cpp.
BINDINGS = {
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1":
        ("b64a1a48a546a69fc4b9c14b7d62442777a6507249abb2dd618029c62cde04f2", "91d3bdd70e410c3a09114412bd649461e73e33b128ac8552ec5895a332b0757c"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283989":
        ("e13919499f54e4694d002f526d3b3369dabe68c707b2cffca28c1af91e40c50b", "98f975ef9276093b3a94e44a4e6c8f678bb15227ae6c4b4c580849806c4d7da4"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283990":
        ("a0465ab6597340d5af8db3ed3074f8f81772effda04b5247b635944f26f6ca84", "431974433de44f356255b460d879ae25ed7f11fa1bef0a87465f04e4430690bb"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283991":
        ("899230e7b57f94a3737acab8e544f6535b7a2a52cba5d9c6e425d0d4d0262072", "9f9a946f5f35edad894327cfb241f4cdb704cc267f6b484f989e0e40c0d039b1"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283992":
        ("16542dec058d617f2c074bc398e20a94468b5b9492c1e962c42f43088e1a8a8a", "bf283998f709c6a7dca1dd6f5d9eba0e760be7d6434712402f13edacd9506f3c"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283993":
        ("537cd645b6c129d8ec5907eacf3ce6bc75c95d11b23eecb5b20492dc9a9d64dd", "2307a8b050c0e0418b194cb3979cc8290ab0df4be02c1f05f274b9183d494252"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283994":
        ("399e0f36156242e7d6976f0978827a11bbc58eddf9be059e264d97337405d3f2", "53b2935df9cc29e565a3ba2cf10436a2af60ea2f8393ce40048795776ad70840"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283995":
        ("cbc59258c6a21175881765c7d46d5b3728cd64b44237a6b489e63ea845cc6aad", "2c0f2b7ebab20180933ab400be15347f66358aefbdfddc489daa689e11b1bc36"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283996":
        ("ee529ae348b6ef83e97f41ce531731e3fd743a9a787a13d870d2bdf52293edb6", "89c9c081390c9402e3a0fda37a10410d85ccfd951d23b09c7b60e5e40f82da4f"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283997":
        ("b287bd7ce4453a5016b9c9b7212c753afa2e303e1f68ed208aba1916c8bb6c7c", "afb505670ecac8ff72b477e9dae39e7bcd974e3648164716cf9799ab29a09c2a"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283998":
        ("29219abb034f4c6dcedaf1afba15d42f325edc01aba852e277689176186c2eea", "160667b4cd77fd8e5ec542549dfe9013c19f86b14811d1e0f84ea695dd0739d3"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_283999":
        ("94c98ca7562dc8e49e1f2cd4e665a355baa1c219e85d5b932bb4362491e4ee17", "9e946f7e92b2a554839ca3d67c850eab6be474e0022232c88927adbe149f1a42"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284000":
        ("1fa188719d987da6d7bcd3dbf8a4eb90889d3ae44d17af7be5454376eb18d0e2", "8166a679a28b2689a696abf189f089da805723f12715f15eeb6f2e08d6581b0e"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284001":
        ("62c88742c33d9d87807e3e58adf8e3941e80fc64ab38c097a02ec8ee65d9a40c", "32bafebc9db15d4cf3f0f6a71dff444bdc4b7dbd7cd68af30ff2bfef32e35177"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284002":
        ("67541c43151ed4acc72fbbac9637eeaac0c688bd24b33ba67021f653537921bb", "801a51484dd27ec793514379fdc775ba55bd4c228cef85e0140ac1f9ba681c0f"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284003":
        ("784e28ec0d242ac9c6ceb069100c392610c5dc3c797f47ec957cb7552e3ee033", "c56861222a4496a88c9a179309f970e97063f28f6618f14d85a33e0943c8baaf"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284004":
        ("c4e045da7d2fd25d10a02af5b961dde996f9be6486e521dd47332855799ba726", "6c509158621c734938ea9b3257fd7ccfa13a77bfbebd112f83270f8601ed1306"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284005":
        ("530cf03e9e681d74f292802b92b7fe359b1294e19a157b8a32001439567e3083", "9cafbad45b67398631d65e44f9d00b88d33daa4458e1103516b3285335f5ff56"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284006":
        ("52d20fe71451456900bcfc4d8ec9de1fc58636b6fa495d5ed2d0a7ba1fdd7333", "899d3b62e657b3a05d4439d807d6f021052e81a0541d07705a88946bee010361"),
    "tri_oracle_attention_head_classifier410_SERIAL_RATIO1_SHARED_CONFIG1_284007":
        ("892868fc68e2107e5229dec86bdc191a24f92c10505f06c68624ee2d36a0ecb4", "52b4b30dcf334c411440cb7f9b4705b1ea1500f77b07de422375de292e3c4a6a"),
    "tri_oracle_attention_output_row_v1_SUPPORT_TEXT1":
        ("dfc62372df2ff5eb14605ef1a18ecfb82703233f8012ee8f8bb0eb16011d4fd5", "6ceeb0f4d4e23b89761a985ebbdaf748c55b4743379ebf2e6a8928f8eb1928ee"),
    "tri_oracle_cumulative_merge447_COMPILED_SIGN_BANK1_AGGREGATOR_SIGN_BANK1_AGGREGATOR_MERGE_TABLE1_RANGE_START0_RANGE_END128":
        ("72f7d6a43adc3b3d8039f57a8b142b6c3bb5779f48515216f537f00ab7e50f07", "1a478abaca3aa23fad5f167847ef09886f54c975ebce61502c550c4a02a894eb"),
    "tri_oracle_cumulative_merge447_COMPILED_SIGN_BANK1_AGGREGATOR_SIGN_BANK1_AGGREGATOR_MERGE_TABLE1_RANGE_START128_RANGE_END256":
        ("0ab3018b4c1c0f574a8c6c3abcdd2617eb3f52af4d5f3b897cd838d9e132617a", "d8883212b25e5b966183024a145e68114c6de37e1cd2e865ffd88d19992c0f20"),
    "tri_oracle_cumulative_merge447_COMPILED_SIGN_BANK1_AGGREGATOR_SIGN_BANK1_AGGREGATOR_MERGE_TABLE1_RANGE_START256_RANGE_END384":
        ("6ca06df22065ad1cb03a43c4eb203bbcaf30bd11ee34351f2c61a4c4d531ffa3", "e5acacf04bba4d223f9acbc4a5f639b45746a6708fd444f6604b128049362d9d"),
    "tri_oracle_cumulative_merge447_COMPILED_SIGN_BANK1_AGGREGATOR_SIGN_BANK1_AGGREGATOR_MERGE_TABLE1_RANGE_START384_RANGE_END512":
        ("f30a6fe085abfe30e455a9c33ab9cf01b843b1eac4f034627cd43619093abf54", "09aa401c1d363c77044b82ae15f83f63048ab2ab38beb3730e99d22cc471f28b"),
    "tri_oracle_cumulative_merge447_COMPILED_SIGN_BANK1_AGGREGATOR_SIGN_BANK1_AGGREGATOR_MERGE_TABLE1_RANGE_START512_RANGE_END576":
        ("a6fe13732c623b9287d6b7dc7f1ff351d67709b4d17f4e2ee87bbc51cc576749", "c03f961a9597d675f96312b3ffe28270fe47a3f56c8ca8f76b4ebea5b2adee2e"),
    "tri_oracle_pre_post_normalizer_frame_next_c_fenced_v1":
        ("d64f2ba4e98a8d9c712c1b3fed51eabfc1f493a9c0e16a55aaeac0e0e369663c", "f800b67632ae17cc1fa8cc20043a3edb9ac1de3b11f3f6c5cb37218974f970d6"),
    "tri_oracle_resolved_row_sizes":
        ("c4c99225933fbdbc262ff82109e99dd4b5de8423b75ac86796a3b581c3044ecc", "5d98a731d176b8c564b5d5179497289a48415e022acf93d6bbfac608b992b5e9"),
    "tri_oracle_retained_ff_handoff_v1":
        ("c469b7e4cbb3514e82290695f7a16b4928fbefa7e3bba62f2830d506615e6a45", "732b7aaacbe9d6c68553439a349360f1dddc22b7e9c3e13907f80962e2ef004a"),
    "tri_oracle_retained_frame_attention_PREDICT_HEADS1":
        ("6ac2066e6af1b5beac1c8c99760d11e0722048878c1ea4906067ad81cc16275c", "50c1f00c33d3015ed6e3eade84c1a9cd76770bccb5dd0938a620ad88adafa26b"),
    "tri_oracle_wac_softmax":
        ("f15e62d5098243c68c10bc77eb7f24b73dad1d86f6a84e2bd5fbfae7e0a0612e", "a4550be490725483d7c81ed5caad3cc1326b4af5eb95d2d10f86fb29d2b52f78"),
    "tri_oracle_wac_softmax_284143":
        ("24a92c8836a21ce1987cdfb96f1762c3b21560db2317c175af4e97d6bcd86416", "7cacfe18eda2a766d44b9709d328ac15eb81038aeda9a62e2f774e884f86b08d"),
    "tri_oracle_wac_softmax_284144":
        ("ea7d1e737051a5c2ec75939c3f682956cc53f1ed976763dc56bf291c63ca281d", "50b4097ddf2fc43d7b7c124f7ae5fe5b0b5ebb897c5334ef7be0e3bf58a0ad58"),
    "tri_oracle_wac_softmax_284145":
        ("91a0bb08a14635321fe17784aa4a3a56d36294811f5903945884cd6562878839", "b94d383095b10e46f683c08b5609ef47d72582f81afe605cd3e92d921a34e4dd"),
    "tri_oracle_wac_softmax_284146":
        ("e93b5b9085448e8a3053f147633a165676fffe8216fe40ccb49c06009828a627", "efd3083ddcea62ec89cd83b1772608bed936e664f7e1b3f798d9b01c5c954db5"),
    "tri_oracle_wac_softmax_284147":
        ("e2de3976c54c3f2956dd391dd444c84b8c43c2dd2825ba3098ac1b94b7e548f3", "f653fa569edec5e22d7b8d0c0e3ac04d09d9d062c5811d5264712b3b79dde849"),
    "tri_oracle_wac_softmax_284148":
        ("aa8e8e7d62a096655cf56534de6dfcb81378c46a0617cb4fa3e51409965ca115", "08d3142414a98264d8479edad9f0ba3d211d2d2d5e3ac33f090b85e1863c2a92"),
    "tri_oracle_wac_softmax_284149":
        ("172bc0239b293147e1559f1e4367b6a023f7690aaa1a5fa848108de162ff5454", "c66ef64f661571ee164674758582fe573191a982078e246801da39b365a16b47"),
    "tri_oracle_wac_softmax_284150":
        ("a90725c05f5c7a12562b036fbca7f69c044bd363a56bbaddd5bbd7d77cdb2bc3", "690eb9392abf2758e8a06897baf4390be208ef967a44016f7ffc60cbce01847b"),
    "tri_oracle_wac_softmax_284151":
        ("90b3dbea19efb9f1436e79a209b7516f8e18a957698930071dca3b15fda7923f", "415f93832aa8caf4d1513a6e1d2ee9e8ff1379d347461135c117feec7903409f"),
    "tri_oracle_wac_softmax_284152":
        ("6b1cba636b77fd4311559166440bd40b581d852c789337a4d7ac2d1b87ae4581", "f6a52e72fce947c57e377c77da826e047b08b33f62e5b5eac2a38d1115db64b0"),
    "tri_oracle_wac_softmax_284153":
        ("96513dd3b916638236d438fca146230f5a08a07c04e64d05de87477d91e1c633", "43a95d33f391abe70c4472b77e8e057f90a99fb36b977a2d4667da40425e85a3"),
    "tri_oracle_wac_softmax_284154":
        ("a5e42ecf639e50dd54789c26f2545af06ecbf03b3743511b88a10e97eb2f8119", "10f7e4d661df21617ed93bd10a43e87d16b89fa0c8ee3dc1040b3cb3bb18a1cf"),
    "tri_oracle_wac_softmax_284155":
        ("4e1915e96551b18258e027561cccc3693911c0aabf861978589f935104cc7374", "80718b20626549f14ca8396332309baabcf801cf83b7858929e105c4e4d3e32f"),
    "tri_oracle_wac_softmax_284156":
        ("1fda18340149dd863c682e56ada5beda4644adbadfc36ab67c43a064028f637f", "58ce1def7ebc9c51924957a657d4fa50237a7ff9eccb9b06ba5219e985862cfc"),
    "tri_oracle_wac_softmax_284157":
        ("d8e41487cadd0b8e438bbfde1d59b2dec796bd3c530b4080e2570822dc524c27", "bd816cdd847966de0692d959ecfcba85d856b476e64fc3acc3af02378560193b"),
    "tri_oracle_wac_softmax_284158":
        ("7949b4aaa4f7def1eedb61c195c219779770880b32d2ecdfa816b9b2099bd4fc", "aaf0eaa378442de7507e31273493f7f37bac50e6c3a3f1d83b71b3004b4d1925"),
    "tri_oracle_wac_softmax_284159":
        ("82ac26ef2b25f2f5ef7c84a55598e399cd6385d59cc2f511c4f6329981571bc9", "1512a8ffeebb14a77120c9d2fabe47bf22df9b0096a182164c3172a77d87e17c"),
    "tri_oracle_wac_softmax_284160":
        ("e4dde3ec475d3df8683b38cb4908358e2e35179b4ba779aa410b5f93dfba8df4", "086bb6d7410ec9ce16af371d3ad966e49423006d45d555f45121d9c66306bb5e"),
    "tri_oracle_wac_softmax_284161":
        ("0bb5b797c56cfcbeb8656d44fdc74014ea720ae727514ae56b489cc0171ca7a2", "ad84732849a270be93c5e01d37f4c6c8127486e34077422f6c9261939a4ab729"),
}
