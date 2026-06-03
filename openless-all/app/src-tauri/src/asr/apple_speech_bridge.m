#import <Foundation/Foundation.h>
#import <Speech/Speech.h>
#import <AVFoundation/AVFoundation.h>

typedef void (*OLAppleSpeechResultCallback)(void *userdata, const char *text, bool is_final);
typedef void (*OLAppleSpeechErrorCallback)(void *userdata, const char *message);
typedef void (*OLAppleSpeechAuthCallback)(void *userdata, NSInteger status);

@interface OLAppleSpeechSession : NSObject
@property(nonatomic, strong) SFSpeechRecognizer *recognizer;
@property(nonatomic, strong) SFSpeechAudioBufferRecognitionRequest *request;
@property(nonatomic, strong) SFSpeechRecognitionTask *task;
@property(nonatomic, copy) NSString *lastText;
@property(nonatomic) OLAppleSpeechResultCallback resultCallback;
@property(nonatomic) OLAppleSpeechErrorCallback errorCallback;
@property(nonatomic) void *userdata;
@property(nonatomic) BOOL finished;
- (instancetype)initWithLocaleIdentifier:(NSString *)localeIdentifier
                          resultCallback:(OLAppleSpeechResultCallback)resultCallback
                            errorCallback:(OLAppleSpeechErrorCallback)errorCallback
                                 userdata:(void *)userdata;
- (BOOL)start:(NSError **)error;
- (void)appendPcm:(const int16_t *)samples count:(NSUInteger)count;
- (void)endAudio;
- (void)cancel;
@end

static void ol_dispatch_result(OLAppleSpeechSession *session, NSString *text, BOOL isFinal) {
    if (session.resultCallback == NULL || text == nil) {
        return;
    }
    const char *utf8 = [text UTF8String];
    if (utf8 == NULL) {
        return;
    }
    session.resultCallback(session.userdata, utf8, isFinal);
}

static void ol_dispatch_error(OLAppleSpeechSession *session, NSString *message) {
    if (session.errorCallback == NULL || message == nil) {
        return;
    }
    const char *utf8 = [message UTF8String];
    if (utf8 == NULL) {
        return;
    }
    session.errorCallback(session.userdata, utf8);
}

@implementation OLAppleSpeechSession

- (instancetype)initWithLocaleIdentifier:(NSString *)localeIdentifier
                          resultCallback:(OLAppleSpeechResultCallback)resultCallback
                           errorCallback:(OLAppleSpeechErrorCallback)errorCallback
                                userdata:(void *)userdata {
    self = [super init];
    if (self) {
        NSLocale *locale = localeIdentifier.length > 0
            ? [NSLocale localeWithLocaleIdentifier:localeIdentifier]
            : [NSLocale currentLocale];
        _recognizer = [[SFSpeechRecognizer alloc] initWithLocale:locale];
        _resultCallback = resultCallback;
        _errorCallback = errorCallback;
        _userdata = userdata;
        _lastText = @"";
        _finished = NO;
    }
    return self;
}

- (BOOL)start:(NSError **)error {
    if (self.recognizer == nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"OpenLessAppleSpeech"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"Speech recognizer is not available for this locale"}];
        }
        return NO;
    }
    if (!self.recognizer.available) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"OpenLessAppleSpeech"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"Speech recognizer is currently unavailable"}];
        }
        return NO;
    }

    SFSpeechAudioBufferRecognitionRequest *request = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    request.shouldReportPartialResults = YES;
    if (@available(macOS 10.15, *)) {
        request.requiresOnDeviceRecognition = YES;
    }
    if (@available(macOS 13.0, *)) {
        request.addsPunctuation = YES;
    }
    self.request = request;

    __weak OLAppleSpeechSession *weakSelf = self;
    self.task = [self.recognizer recognitionTaskWithRequest:request
                                              resultHandler:^(SFSpeechRecognitionResult * _Nullable result, NSError * _Nullable taskError) {
        OLAppleSpeechSession *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (result != nil) {
            NSString *text = result.bestTranscription.formattedString ?: @"";
            strongSelf.lastText = text;
            ol_dispatch_result(strongSelf, text, result.final);
            if (result.final) {
                strongSelf.finished = YES;
            }
        }
        if (taskError != nil) {
            // Error 216 is commonly emitted when ending live audio; VoiceInput
            // ignores it as a benign terminal callback.
            if (taskError.code != 216 && !strongSelf.finished) {
                ol_dispatch_error(strongSelf, taskError.localizedDescription ?: @"Apple Speech recognition failed");
            }
        }
    }];

    if (self.task == nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"OpenLessAppleSpeech"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to create Apple Speech recognition task"}];
        }
        return NO;
    }
    return YES;
}

- (void)appendPcm:(const int16_t *)samples count:(NSUInteger)count {
    if (samples == NULL || count == 0 || self.request == nil) {
        return;
    }

    AVAudioFormat *format = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                             sampleRate:16000.0
                                                               channels:1
                                                            interleaved:NO];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format
                                                              frameCapacity:(AVAudioFrameCount)count];
    buffer.frameLength = (AVAudioFrameCount)count;
    float *dest = buffer.floatChannelData[0];
    for (NSUInteger i = 0; i < count; i++) {
        dest[i] = ((float)samples[i]) / 32768.0f;
    }
    [self.request appendAudioPCMBuffer:buffer];
}

- (void)endAudio {
    [self.request endAudio];
}

- (void)cancel {
    self.resultCallback = NULL;
    self.errorCallback = NULL;
    self.userdata = NULL;
    [self.task cancel];
    self.task = nil;
    self.request = nil;
    self.finished = YES;
}

@end

NSInteger ol_apple_speech_authorization_status(void) {
    return [SFSpeechRecognizer authorizationStatus];
}

void ol_apple_speech_request_authorization(OLAppleSpeechAuthCallback callback, void *userdata) {
    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) {
        if (callback != NULL) {
            callback(userdata, status);
        }
    }];
}

void *ol_apple_speech_session_create(const char *locale_identifier,
                                     OLAppleSpeechResultCallback result_callback,
                                     OLAppleSpeechErrorCallback error_callback,
                                     void *userdata) {
    @autoreleasepool {
        NSString *locale = locale_identifier != NULL
            ? [NSString stringWithUTF8String:locale_identifier]
            : @"";
        OLAppleSpeechSession *session = [[OLAppleSpeechSession alloc] initWithLocaleIdentifier:locale
                                                                                resultCallback:result_callback
                                                                                 errorCallback:error_callback
                                                                                      userdata:userdata];
        return (__bridge_retained void *)session;
    }
}

bool ol_apple_speech_session_start(void *session_ptr, char *error_buffer, size_t error_buffer_len) {
    @autoreleasepool {
        if (session_ptr == NULL) {
            return false;
        }
        OLAppleSpeechSession *session = (__bridge OLAppleSpeechSession *)session_ptr;
        NSError *error = nil;
        BOOL ok = [session start:&error];
        if (!ok && error_buffer != NULL && error_buffer_len > 0) {
            NSString *message = error.localizedDescription ?: @"Apple Speech recognition failed to start";
            const char *utf8 = [message UTF8String];
            if (utf8 != NULL) {
                strlcpy(error_buffer, utf8, error_buffer_len);
            }
        }
        return ok;
    }
}

void ol_apple_speech_session_append_pcm(void *session_ptr, const int16_t *samples, size_t sample_count) {
    @autoreleasepool {
        if (session_ptr == NULL) {
            return;
        }
        OLAppleSpeechSession *session = (__bridge OLAppleSpeechSession *)session_ptr;
        [session appendPcm:samples count:(NSUInteger)sample_count];
    }
}

void ol_apple_speech_session_end_audio(void *session_ptr) {
    @autoreleasepool {
        if (session_ptr == NULL) {
            return;
        }
        OLAppleSpeechSession *session = (__bridge OLAppleSpeechSession *)session_ptr;
        [session endAudio];
    }
}

void ol_apple_speech_session_cancel(void *session_ptr) {
    @autoreleasepool {
        if (session_ptr == NULL) {
            return;
        }
        OLAppleSpeechSession *session = (__bridge OLAppleSpeechSession *)session_ptr;
        [session cancel];
    }
}

void ol_apple_speech_session_release(void *session_ptr) {
    @autoreleasepool {
        if (session_ptr == NULL) {
            return;
        }
        OLAppleSpeechSession *session = (__bridge_transfer OLAppleSpeechSession *)session_ptr;
        [session cancel];
        session = nil;
    }
}
