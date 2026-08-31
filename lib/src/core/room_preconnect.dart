// Copyright 2025 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:async';

import '../logger.dart';
import '../preconnect/pre_connect_audio_buffer.dart';
import '../track/options.dart' show AudioCaptureOptions;
import 'room.dart';

extension RoomPreConnect on Room {
  /// Runs an async [operation] while a pre-connect audio buffer records.
  ///
  /// This is primarily used for voice agent experiences to reduce perceived
  /// latency: the microphone starts recording before [Room.connect] completes,
  /// and the buffered audio is sent to the agent once it becomes active.
  ///
  /// If [operation] throws, recording is stopped and the buffer is reset
  /// (discarding any buffered audio).
  ///
  /// Example:
  /// ```dart
  /// await room.withPreConnectAudio(
  ///   () async {
  ///     final creds = await tokenService.fetch();
  ///     await room.connect(creds.serverUrl, creds.participantToken);
  ///     return true;
  ///   },
  ///   timeout: const Duration(seconds: 20),
  ///   onError: (error) => logger.warning('Preconnect failed: $error'),
  /// );
  /// ```
  ///
  /// - Note: Ensure microphone permissions are granted early in your app
  ///   lifecycle so pre-connect can start without additional prompts.
  /// - SeeAlso: [PreConnectAudioBuffer]
  Future<T> withPreConnectAudio<T>(
    Future<T> Function() operation, {
    Duration timeout = const Duration(seconds: 10),
    PreConnectOnError? onError,
  }) async {
    preConnectAudioBuffer.setErrorHandler(onError);
    await preConnectAudioBuffer.startRecording(timeout: timeout);
    try {
      final result = await operation();
      unawaited(() async {
        try {
          await preConnectAudioBuffer.agentReadyFuture;
        } catch (error, stackTrace) {
          logger.warning('[Preconnect] agent readiness wait failed: $error', error, stackTrace);
        } finally {
          await preConnectAudioBuffer.reset();
        }
      }());
      return result;
    } catch (error) {
      await preConnectAudioBuffer.stopRecording(withError: error);
      await preConnectAudioBuffer.reset();
      logger.warning('[Preconnect] operation failed with error: $error');
      rethrow;
    }
  }

  /// Manual-mode counterpart of [withPreConnectAudio], for apps whose agent
  /// participant becomes ACTIVE before it can actually receive the buffer
  /// (e.g. an agent that joins the room first and registers its byte-stream
  /// handler only once its pipeline is up). The built-in agent-active trigger
  /// is disabled; the app calls [sendPreConnectAudioTo] at its own readiness
  /// signal, or [resetPreConnectAudio] to discard.
  ///
  /// A watcher is armed here so that HOWEVER delivery settles — sent, failed,
  /// or [timeout] elapsed with no send — capture stops and the buffer is
  /// released; [preConnectAudioDone] completes (or errors) at that moment.
  ///
  /// Throws when audio capture cannot start (see
  /// [PreConnectAudioBuffer.startRecording]); nothing is left armed in that
  /// case.
  Future<void> startPreConnectAudio({
    Duration timeout = const Duration(seconds: 20),
    AudioCaptureOptions? captureOptions,
    PreConnectOnError? onError,
  }) async {
    preConnectAudioBuffer.setErrorHandler(onError);
    // Arm the watcher BEFORE starting: a capture that fails to start settles
    // agentReadyFuture with its error, and without a listener already attached
    // that error would surface as an unhandled async error while the caller is
    // busy degrading to a plain connect. Reading the future here binds to the
    // same completer startRecording's timer and completions settle.
    final done = preConnectAudioBuffer.agentReadyFuture;
    unawaited(() async {
      try {
        await done;
      } catch (error, stackTrace) {
        logger.warning('[Preconnect] manual buffer not delivered: $error', error, stackTrace);
      } finally {
        await preConnectAudioBuffer.reset();
      }
    }());
    await preConnectAudioBuffer.startRecording(
      timeout: timeout,
      autoSendOnAgentActive: false,
      captureOptions: captureOptions,
    );
  }

  /// Sends the manual-mode buffer to [agentIdentity]. One shot; rethrows on a
  /// failed send (the watcher armed by [startPreConnectAudio] releases the
  /// capture either way).
  Future<void> sendPreConnectAudioTo(String agentIdentity) => preConnectAudioBuffer.sendToAgent(agentIdentity);

  /// Discards the manual-mode buffer without sending (e.g. the readiness
  /// signal arrived but no agent participant is visible to deliver to).
  Future<void> resetPreConnectAudio() => preConnectAudioBuffer.reset();

  /// Settles when manual-mode delivery does: completes once the buffer was
  /// sent, errors on a failed send or on [startPreConnectAudio]'s timeout
  /// elapsing with no send. Lets the app tie UI state ("already listening")
  /// to whether buffered speech can still reach the agent.
  ///
  /// Read it ONCE, after [startPreConnectAudio] returns and before delivery
  /// settles, and hold the future: the underlying completer is recreated after
  /// completion, so a read after settlement returns a fresh, never-completing
  /// future.
  Future<void> get preConnectAudioDone => preConnectAudioBuffer.agentReadyFuture;
}
