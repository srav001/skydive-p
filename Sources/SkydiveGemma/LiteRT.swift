// Adapted from Skyfall (Kamil Pyc), MIT, commit 660335cb9220cb9ad1d5fc0aaf26fb249a54098d.
// Raw LiteRT-LM pinned C ABI; private to the serialized inference context.
import Foundation

/// `KLiteRtLmStatus` code returned by every C function.
typealias LitertStatus = Int32

let STATUS_OK: LitertStatus = 0

/// `InputDataType`: plain text (UTF-8 bytes).
let INPUT_DATA_TYPE_TEXT: Int32 = 0
/// `SamplerType::UNSPECIFIED` — the sampler values are set field by field.
let SAMPLER_TYPE_UNSPECIFIED: Int32 = 0

/// The resolved symbol table of one loaded `liblitert-lm.dylib`.
final class LitertLib {
    private let handle: UnsafeMutableRawPointer

    // -- input data --
    let setMinLogLevel: @convention(c) (Int32) -> LitertStatus
    let inputDataCreate: @convention(c) (Int32, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let inputDataDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus

    // -- engine settings --
    let engineSettingsCreate: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let engineSettingsDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let engineSettingsSetMaxNumTokens: @convention(c) (UnsafeMutableRawPointer?, Int32) -> LitertStatus
    let engineSettingsSetLitertDispatchLibDir: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> LitertStatus
    let engineSettingsSetCacheDir: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> LitertStatus

    // -- engine --
    let engineCreate: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let engineDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let engineCreateSession: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus

    // -- sampler --
    let samplerParamsCreate: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let samplerParamsDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let samplerParamsSetTopK: @convention(c) (UnsafeMutableRawPointer?, Int32) -> LitertStatus
    let samplerParamsSetTemperature: @convention(c) (UnsafeMutableRawPointer?, Float) -> LitertStatus

    // -- session config --
    let sessionConfigCreate: @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let sessionConfigDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let sessionConfigSetApplyPromptTemplate: @convention(c) (UnsafeMutableRawPointer?, Bool) -> LitertStatus
    let sessionConfigSetSamplerParams: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> LitertStatus
    let sessionConfigSetMaxOutputTokens: @convention(c) (UnsafeMutableRawPointer?, Int32) -> LitertStatus

    // -- session --
    let sessionDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let sessionClone: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let sessionRunPrefill: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, Int) -> LitertStatus
    let sessionRunTextScoring: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UnsafePointer<CChar>?>?, Int, Bool, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus

    // -- responses --
    let responsesDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let responsesGetNumCandidates: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt>?) -> LitertStatus
    let responsesHasScoreAt: @convention(c) (UnsafeMutableRawPointer?, UInt, UnsafeMutablePointer<Bool>?) -> LitertStatus
    let responsesGetScoreAt: @convention(c) (UnsafeMutableRawPointer?, UInt, UnsafeMutablePointer<Float>?) -> LitertStatus

    // -- thinking config --
    let thinkingConfigCreate: @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let thinkingConfigDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let thinkingConfigSetEnableThinking: @convention(c) (UnsafeMutableRawPointer?, Bool) -> LitertStatus
    let thinkingConfigSetThinkingTokenBudget: @convention(c) (UnsafeMutableRawPointer?, Int32) -> LitertStatus

    // -- conversation config --
    let conversationConfigCreate: @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let conversationConfigDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let conversationConfigSetSessionConfig: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> LitertStatus
    let conversationConfigSetThinkingConfig: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> LitertStatus

    // -- conversation --
    let conversationCreate: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let conversationDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let conversationSendMessage: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let conversationOptionalArgsCreate: @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> LitertStatus
    let conversationOptionalArgsDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus
    let conversationOptionalArgsSetMaxOutputTokens: @convention(c) (UnsafeMutableRawPointer?, Int32) -> LitertStatus

    let jsonResponseGetString: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> LitertStatus
    let jsonResponseDelete: @convention(c) (UnsafeMutableRawPointer?) -> LitertStatus

    private init(handle: UnsafeMutableRawPointer, path: String) throws {
        self.handle = handle
        self.setMinLogLevel = try Self.symbol(handle, "litert_lm_set_min_log_level", path: path)
        self.inputDataCreate = try Self.symbol(handle, "litert_lm_input_data_create", path: path)
        self.inputDataDelete = try Self.symbol(handle, "litert_lm_input_data_delete", path: path)
        self.engineSettingsCreate = try Self.symbol(handle, "litert_lm_engine_settings_create", path: path)
        self.engineSettingsDelete = try Self.symbol(handle, "litert_lm_engine_settings_delete", path: path)
        self.engineSettingsSetMaxNumTokens = try Self.symbol(handle, "litert_lm_engine_settings_set_max_num_tokens", path: path)
        self.engineSettingsSetLitertDispatchLibDir = try Self.symbol(handle, "litert_lm_engine_settings_set_litert_dispatch_lib_dir", path: path)
        self.engineSettingsSetCacheDir = try Self.symbol(handle, "litert_lm_engine_settings_set_cache_dir", path: path)
        self.engineCreate = try Self.symbol(handle, "litert_lm_engine_create", path: path)
        self.engineDelete = try Self.symbol(handle, "litert_lm_engine_delete", path: path)
        self.engineCreateSession = try Self.symbol(handle, "litert_lm_engine_create_session", path: path)
        self.samplerParamsCreate = try Self.symbol(handle, "litert_lm_sampler_params_create", path: path)
        self.samplerParamsDelete = try Self.symbol(handle, "litert_lm_sampler_params_delete", path: path)
        self.samplerParamsSetTopK = try Self.symbol(handle, "litert_lm_sampler_params_set_top_k", path: path)
        self.samplerParamsSetTemperature = try Self.symbol(handle, "litert_lm_sampler_params_set_temperature", path: path)
        self.sessionConfigCreate = try Self.symbol(handle, "litert_lm_session_config_create", path: path)
        self.sessionConfigDelete = try Self.symbol(handle, "litert_lm_session_config_delete", path: path)
        self.sessionConfigSetApplyPromptTemplate = try Self.symbol(handle, "litert_lm_session_config_set_apply_prompt_template", path: path)
        self.sessionConfigSetSamplerParams = try Self.symbol(handle, "litert_lm_session_config_set_sampler_params", path: path)
        self.sessionConfigSetMaxOutputTokens = try Self.symbol(handle, "litert_lm_session_config_set_max_output_tokens", path: path)
        self.sessionDelete = try Self.symbol(handle, "litert_lm_session_delete", path: path)
        self.sessionClone = try Self.symbol(handle, "litert_lm_session_clone", path: path)
        self.sessionRunPrefill = try Self.symbol(handle, "litert_lm_session_run_prefill", path: path)
        self.sessionRunTextScoring = try Self.symbol(handle, "litert_lm_session_run_text_scoring", path: path)
        self.responsesDelete = try Self.symbol(handle, "litert_lm_responses_delete", path: path)
        self.responsesGetNumCandidates = try Self.symbol(handle, "litert_lm_responses_get_num_candidates", path: path)
        self.responsesHasScoreAt = try Self.symbol(handle, "litert_lm_responses_has_score_at", path: path)
        self.responsesGetScoreAt = try Self.symbol(handle, "litert_lm_responses_get_score_at", path: path)
        self.thinkingConfigCreate = try Self.symbol(handle, "litert_lm_thinking_config_create", path: path)
        self.thinkingConfigDelete = try Self.symbol(handle, "litert_lm_thinking_config_delete", path: path)
        self.thinkingConfigSetEnableThinking = try Self.symbol(handle, "litert_lm_thinking_config_set_enable_thinking", path: path)
        self.thinkingConfigSetThinkingTokenBudget = try Self.symbol(handle, "litert_lm_thinking_config_set_thinking_token_budget", path: path)
        self.conversationConfigCreate = try Self.symbol(handle, "litert_lm_conversation_config_create", path: path)
        self.conversationConfigDelete = try Self.symbol(handle, "litert_lm_conversation_config_delete", path: path)
        self.conversationConfigSetSessionConfig = try Self.symbol(handle, "litert_lm_conversation_config_set_session_config", path: path)
        self.conversationConfigSetThinkingConfig = try Self.symbol(handle, "litert_lm_conversation_config_set_thinking_config", path: path)
        self.conversationCreate = try Self.symbol(handle, "litert_lm_conversation_create", path: path)
        self.conversationDelete = try Self.symbol(handle, "litert_lm_conversation_delete", path: path)
        self.conversationSendMessage = try Self.symbol(handle, "litert_lm_conversation_send_message", path: path)
        self.conversationOptionalArgsCreate = try Self.symbol(handle, "litert_lm_conversation_optional_args_create", path: path)
        self.conversationOptionalArgsDelete = try Self.symbol(handle, "litert_lm_conversation_optional_args_delete", path: path)
        self.conversationOptionalArgsSetMaxOutputTokens = try Self.symbol(handle, "litert_lm_conversation_optional_args_set_max_output_tokens", path: path)
        self.jsonResponseGetString = try Self.symbol(handle, "litert_lm_json_response_get_string", path: path)
        self.jsonResponseDelete = try Self.symbol(handle, "litert_lm_json_response_delete", path: path)
    }

    /// Load `path` and resolve every symbol up front.
    static func open(path: String) throws -> LitertLib {
        guard let handle = dlopen(path, RTLD_NOW) else {
            throw GemmaError(
                "could not load the LiteRT-LM library \(path)"
            )
        }
        do { return try LitertLib(handle: handle, path: path) } catch { dlclose(handle); throw error }
    }

    private static func symbol<T>(
        _ handle: UnsafeMutableRawPointer, _ name: String, path: String
    ) throws -> T {
        guard let address = dlsym(handle, name) else {
            throw GemmaError("\(path) does not export \(name) (a LiteRT-LM C library)")
        }
        return unsafeBitCast(address, to: T.self)
    }

    deinit {
        dlclose(handle)
    }
}
