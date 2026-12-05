// MARK: - Jarvis (assistant vocal Gemini)

final class JarvisListener: @unchecked Sendable {
  private let engine = AVAudioEngine()
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
  private let lock = NSLock()
  private var text = ""

  static func requestPermissions() async -> Bool {
    let speechOK = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
      SFSpeechRecognizer.requestAuthorization { @Sendable status in
        c.resume(returning: status == .authorized)
      }
    }
    let micOK = await AVAudioApplication.requestRecordPermission()
    return speechOK && micOK
  }

  func start() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
    try session.setActive(true, options: .notifyOthersOnDeactivation)
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    request = req
    setText("")
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in
      self?.request?.append(buffer)
    }
    engine.prepare()
    try engine.start()
    task = recognizer?.recognitionTask(with: req) { @Sendable [weak self] result, _ in
      if let result {
        self?.setText(result.bestTranscription.formattedString)
      }
    }
  }

  func stop() -> String {
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    request?.endAudio()
    task?.cancel()
    request = nil
    task = nil
    lock.lock()
    defer { lock.unlock() }
    return text
  }

  private func setText(_ value: String) {
    lock.lock()
    text = value
    lock.unlock()
  }
}

@Observable
@MainActor
final class JarvisAssistant {
  enum Phase { case idle, listening, thinking }

  var phase: Phase = .idle
  var lastAnswer: String = ""
  var showKeyPrompt: Bool = false
  var keyDraft: String = ""

  @ObservationIgnored private let listener = JarvisListener()
  @ObservationIgnored private let synth = AVSpeechSynthesizer()

  var apiKey: String { UserDefaults.standard.string(forKey: "geminiKey") ?? "" }

  func saveKey() {
    UserDefaults.standard.set(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "geminiKey")
    keyDraft = ""
  }

  func tap(image: UIImage?) async {
    switch phase {
    case .idle:
      synth.stopSpeaking(at: .immediate)
      if apiKey.isEmpty {
        showKeyPrompt = true
        return
      }
      guard await JarvisListener.requestPermissions() else {
        say("Autorise le micro et la reconnaissance vocale dans les réglages.")
        return
      }
      do {
        try listener.start()
        phase = .listening
      } catch {
        say("Je n'arrive pas à utiliser le micro.")
      }
    case .listening:
      try? await Task.sleep(for: .milliseconds(400))
      let question = listener.stop()
      guard !question.isEmpty else {
        phase = .idle
        say("Je n'ai rien entendu.")
        return
      }
      phase = .thinking
      let answer: String
      do {
        answer = try await ask(question, image: image)
      } catch {
        answer = "Erreur : " + error.localizedDescription
      }
      lastAnswer = answer
      phase = .idle
      say(answer)
    case .thinking:
      break
    }
  }

  private func say(_ text: String) {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .spokenAudio, options: [])
    try? session.setActive(true)
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
    synth.speak(utterance)
  }

  private func ask(_ question: String, image: UIImage?) async throws -> String {
    var parts: [[String: Any]] = []
    if let image, let jpeg = image.jpegData(compressionQuality: 0.7) {
      parts.append(["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
    }
    parts.append(["text": question])
    let prompt = "Tu es Jarvis, un assistant vocal dans des lunettes connectées. L'image jointe est ce que voit l'utilisateur en ce moment. Réponds en français, en deux ou trois phrases courtes, sans listes ni mise en forme, car ta réponse sera lue à voix haute."
    let body: [String: Any] = [
      "system_instruction": ["parts": [["text": prompt]]],
      "contents": [["role": "user", "parts": parts]],
    ]
    var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-flash-latest:generateContent")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 30
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, _) = try await URLSession.shared.data(for: request)
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    if let error = json?["error"] as? [String: Any] {
      return "Erreur Gemini : " + ((error["message"] as? String) ?? "inconnue")
    }
    let candidates = json?["candidates"] as? [[String: Any]]
    let content = candidates?.first?["content"] as? [String: Any]
    let textParts = content?["parts"] as? [[String: Any]] ?? []
    let text = textParts.compactMap { $0["text"] as? String }.joined(separator: " ")
    return text.isEmpty ? "Je n'ai pas de réponse." : text
  }
}

extension CameraView {
  @ViewBuilder
  var jarvisPanel: some View {
    if viewModel.isStreaming {
      VStack(spacing: 8) {
        if jarvis.phase == .listening || !jarvis.lastAnswer.isEmpty {
          Text(jarvis.phase == .listening ? "J'écoute… appuie sur Envoyer quand tu as fini." : jarvis.lastAnswer)
            .font(.system(size: 14))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(6)
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        HStack(spacing: 10) {
          Button {
            Task { await jarvis.tap(image: viewModel.currentVideoFrame) }
          } label: {
            Label(jarvisTitle, systemImage: jarvis.phase == .listening ? "waveform" : "sparkles")
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(.white)
              .frame(maxWidth: .infinity)
              .frame(height: 50)
              .background(jarvis.phase == .listening ? Color.blue.opacity(0.7) : Color.white.opacity(0.18))
              .clipShape(Capsule())
          }
          .disabled(jarvis.phase == .thinking)
          Button {
            jarvis.keyDraft = ""
            jarvis.showKeyPrompt = true
          } label: {
            Image(systemName: "key.fill")
              .foregroundStyle(.white)
              .frame(width: 50, height: 50)
              .background(.ultraThinMaterial)
              .clipShape(Circle())
          }
        }
      }
    }
  }

  var jarvisTitle: String {
    switch jarvis.phase {
    case .idle: return "Jarvis"
    case .listening: return "Envoyer"
    case .thinking: return "Réflexion…"
    }
  }
}
