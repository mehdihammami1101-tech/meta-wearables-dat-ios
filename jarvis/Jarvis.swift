// MARK: - Jarvis (conversation en direct avec Gemini Live)

enum JarvisEvent: Sendable {
  case status(String)
  case failed(String)
  case said(String)
  case turnComplete
  case interrupted
}

final class JarvisLive: @unchecked Sendable {
  private let apiKey: String
  private let onEvent: @Sendable (JarvisEvent) -> Void
  private var ws: URLSessionWebSocketTask?
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
  private var ready = false
  private var stopped = false
  private var sentAudio = 0
  private var sentVideo = 0
  private var recvMessages = 0
  private var recvAudio = 0
  private var inputInfo = "micro ?"
  private var taps = 0
  private var restarts = 0
  private var observer: NSObjectProtocol?

  var debugLine: String {
    "micro envoyé \(sentAudio) · images \(sentVideo) · reçus \(recvMessages) · son reçu \(recvAudio) · taps \(taps) · relances \(restarts) · \(inputInfo)"
  }

  init(apiKey: String, onEvent: @escaping @Sendable (JarvisEvent) -> Void) {
    self.apiKey = apiKey
    self.onEvent = onEvent
  }

  static func requestMic() async -> Bool {
    await AVAudioApplication.requestRecordPermission()
  }

  // Étape 1 : trouver les modèles « live » disponibles avec cette clé (sert aussi de test de connexion).
  private func liveModels() async throws -> [String] {
    var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")!)
    request.timeoutInterval = 20
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    let (data, response) = try await URLSession.shared.data(for: request)
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    if let error = json?["error"] as? [String: Any] {
      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
      throw NSError(domain: "Gemini", code: code, userInfo: [NSLocalizedDescriptionKey: "Erreur Gemini \(code) : " + ((error["message"] as? String) ?? "inconnue")])
    }
    let models = json?["models"] as? [[String: Any]] ?? []
    let banned = ["transcribe", "translat", "tts", "s2st"]
    let names = models.compactMap { m -> String? in
      guard let name = m["name"] as? String,
        let methods = m["supportedGenerationMethods"] as? [String],
        methods.contains("bidiGenerateContent"),
        !banned.contains(where: { name.contains($0) })
      else { return nil }
      return name
    }
    return names.sorted(by: >)
  }

  func start() async {
    let models: [String]
    do {
      onEvent(.status("Connexion à Gemini…"))
      models = try await liveModels()
    } catch {
      onEvent(.failed("Pas de connexion à Gemini : " + error.localizedDescription))
      return
    }
    guard !models.isEmpty else {
      onEvent(.failed("Aucun modèle Gemini Live disponible avec cette clé."))
      return
    }
    var lastError = ""
    for model in models.prefix(3) {
      for proactive in [false] {
        if stopped { return }
        if let error = await attempt(model: model, proactive: proactive) {
          lastError = model + " : " + error
          continue
        }
        do {
          try await startAudio()
        } catch {
          onEvent(.failed("Micro indisponible : " + error.localizedDescription))
          stop()
          return
        }
        ready = true
        let short = model.replacingOccurrences(of: "models/", with: "")
        onEvent(.status("Jarvis t'écoute (" + short + ")"))
        receiveLoop()
        let hello = ["realtimeInput": ["text": "Dis bonjour en une courte phrase pour montrer que tu m'entends bien."]]
        ws?.send(.string(Self.json(hello))) { _ in }
        return
      }
    }
    onEvent(.failed("Connexion refusée. " + lastError))
  }

  private func attempt(model: String, proactive: Bool) async -> String? {
    let urlString = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=" + apiKey
    guard let url = URL(string: urlString) else { return "clé invalide" }
    let task = URLSession.shared.webSocketTask(with: url)
    task.maximumMessageSize = 16 * 1024 * 1024
    ws = task
    task.resume()
    let prompt = "Tu es Jarvis, l'assistant vocal intégré à des lunettes connectées. Tu reçois en direct la voix de l'utilisateur et une image par seconde de ce qu'il voit. Réponds toujours en français, brièvement et naturellement, comme dans une vraie conversation. Si tu vois qu'il est en train de faire une erreur ou quelque chose de dangereux, interviens tout de suite, même s'il ne t'a rien demandé, et n'hésite pas à lui dire stop. Chaque image porte en haut à gauche, en jaune, la date et l'heure exactes de sa capture. Tu reçois aussi des messages [Info système] qui indiquent quand la caméra est coupée ou de nouveau active. Si la caméra est coupée, ne décris pas la scène comme si tu la voyais encore : dis que tu ne vois plus rien. Début de la session : " + JarvisAssistant.timeLabel(Date()) + "."
    var setup: [String: Any] = [
      "model": model,
      "generationConfig": ["responseModalities": ["AUDIO"]],
      "systemInstruction": ["parts": [["text": prompt]]],
      "outputAudioTranscription": [String: Any](),
    ]
    if proactive {
      setup["proactivity"] = ["proactiveAudio": true]
    }
    do {
      try await task.send(.string(Self.json(["setup": setup])))
      let message = try await task.receive()
      if let obj = Self.parse(message), obj["setupComplete"] != nil {
        return nil
      }
      task.cancel(with: .normalClosure, reason: nil)
      return "réponse inattendue"
    } catch {
      let reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
      task.cancel(with: .normalClosure, reason: nil)
      return reason.isEmpty ? error.localizedDescription : reason
    }
  }

  private func receiveLoop() {
    guard let task = ws else { return }
    task.receive { [weak self] result in
      guard let self, !self.stopped else { return }
      switch result {
      case .success(let message):
        if let obj = Self.parse(message) { self.handle(obj) }
        self.receiveLoop()
      case .failure(let error):
        let reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        self.onEvent(.failed("Connexion coupée : " + (reason.isEmpty ? error.localizedDescription : reason)))
        self.stop()
      }
    }
  }

  private func handle(_ obj: [String: Any]) {
    recvMessages += 1
    if obj["goAway"] != nil {
      onEvent(.status("Gemini va bientôt couper la session."))
    }
    guard let content = obj["serverContent"] as? [String: Any] else { return }
    if (content["interrupted"] as? Bool) == true {
      player.stop()
      player.play()
      onEvent(.interrupted)
    }
    if let turn = content["modelTurn"] as? [String: Any], let parts = turn["parts"] as? [[String: Any]] {
      for part in parts {
        if let inline = part["inlineData"] as? [String: Any], let b64 = inline["data"] as? String,
          let data = Data(base64Encoded: b64)
        {
          recvAudio += 1
          play(data)
        }
      }
    }
    if let out = content["outputTranscription"] as? [String: Any], let text = out["text"] as? String {
      onEvent(.said(text))
    }
    if (content["turnComplete"] as? Bool) == true {
      onEvent(.turnComplete)
    }
  }

  private func startAudio() async throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
    try session.setActive(true)
    // Laisse l'iPhone basculer le son vers les lunettes avant de démarrer le moteur.
    try? await Task.sleep(for: .milliseconds(600))
    engine.attach(player)
    try configureAndStartEngine()
    observer = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { [weak self] _ in
      self?.restartEngine()
    }
  }

  private func configureAndStartEngine() throws {
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    engine.disconnectNodeOutput(player)
    engine.connect(player, to: engine.mainMixerNode, format: playFormat)
    let route = AVAudioSession.sharedInstance().currentRoute
    let inPort = route.inputs.first?.portName ?? "?"
    let outPort = route.outputs.first?.portName ?? "?"
    let inFormat = input.outputFormat(forBus: 0)
    inputInfo = "\(inPort) \(Int(inFormat.sampleRate)) Hz → \(outPort)"
    input.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable [weak self] buffer, _ in
      self?.processMic(buffer)
    }
    engine.prepare()
    try engine.start()
    player.play()
  }

  private func restartEngine() {
    guard !stopped else { return }
    restarts += 1
    engine.stop()
    try? configureAndStartEngine()
  }

  private func processMic(_ buffer: AVAudioPCMBuffer) {
    taps += 1
    guard ready, !stopped, let task = ws else { return }
    let inCount = Int(buffer.frameLength)
    let inRate = buffer.format.sampleRate
    guard inCount > 0, inRate > 0 else { return }
    var mono = [Float](repeating: 0, count: inCount)
    if let f = buffer.floatChannelData {
      for i in 0..<inCount { mono[i] = f[0][i] }
    } else if let p = buffer.int16ChannelData {
      for i in 0..<inCount { mono[i] = Float(p[0][i]) / 32768 }
    } else {
      return
    }
    let outCount = Int(Double(inCount) * 16000 / inRate)
    guard outCount > 0 else { return }
    var pcm = [Int16](repeating: 0, count: outCount)
    for j in 0..<outCount {
      let src = min(inCount - 1, Int(Double(j) * inRate / 16000))
      pcm[j] = Int16(max(-1, min(1, mono[src])) * 32767)
    }
    let data = pcm.withUnsafeBytes { Data($0) }
    let msg = ["realtimeInput": ["audio": ["data": data.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]]
    sentAudio += 1
    task.send(.string(Self.json(msg))) { _ in }
  }

  /// Ajoute une information au contexte sans déclencher de réponse.
  func sendNote(_ text: String) {
    guard ready, !stopped, let task = ws else { return }
    let msg: [String: Any] = [
      "clientContent": ["turns": [["role": "user", "parts": [["text": text]]]], "turnComplete": false]
    ]
    task.send(.string(Self.json(msg))) { _ in }
  }

  func sendVideo(_ jpeg: Data) {
    guard ready, !stopped, let task = ws else { return }
    let msg = ["realtimeInput": ["video": ["data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]]]
    sentVideo += 1
    task.send(.string(Self.json(msg))) { _ in }
  }

  private func play(_ pcm: Data) {
    let count = pcm.count / 2
    guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(count)),
      let channel = buffer.floatChannelData
    else { return }
    buffer.frameLength = AVAudioFrameCount(count)
    pcm.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for i in 0..<count {
        channel[0][i] = Float(Int16(littleEndian: samples[i])) / 32768
      }
    }
    player.scheduleBuffer(buffer, completionHandler: nil)
  }

  func stop() {
    if stopped { return }
    stopped = true
    ready = false
    ws?.cancel(with: .normalClosure, reason: nil)
    ws = nil
    if let observer { NotificationCenter.default.removeObserver(observer) }
    observer = nil
    engine.inputNode.removeTap(onBus: 0)
    player.stop()
    engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private static func json(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
    return String(data: data, encoding: .utf8) ?? "{}"
  }

  private static func parse(_ message: URLSessionWebSocketTask.Message) -> [String: Any]? {
    let data: Data?
    switch message {
    case .data(let d): data = d
    case .string(let s): data = s.data(using: .utf8)
    @unknown default: data = nil
    }
    guard let data else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }
}

@Observable
@MainActor
final class JarvisAssistant {
  var isLive: Bool = false
  var status: String = ""
  var transcript: String = ""
  var debug: String = ""
  var showKeyPrompt: Bool = false
  var keyDraft: String = ""

  @ObservationIgnored private var live: JarvisLive?
  @ObservationIgnored private var videoTask: Task<Void, Never>?
  @ObservationIgnored private var newTurn = true

  var apiKey: String { UserDefaults.standard.string(forKey: "geminiKey") ?? "" }

  init() {
    UserDefaults.standard.set(false, forKey: "jarvisLive")
  }

  nonisolated static func timeLabel(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "fr_FR")
    f.dateFormat = "dd/MM/yyyy HH:mm:ss"
    return f.string(from: date)
  }

  /// Réduit l'image et y inscrit l'heure de capture.
  static func stamp(_ image: UIImage, label: String) -> UIImage {
    let scale = min(1, 640 / max(image.size.width, 1))
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
      let attrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: 18, weight: .bold),
        .foregroundColor: UIColor.yellow,
        .backgroundColor: UIColor.black.withAlphaComponent(0.6),
      ]
      ((" " + label + " ") as NSString).draw(at: CGPoint(x: 8, y: 8), withAttributes: attrs)
    }
  }

  func saveKey() {
    UserDefaults.standard.set(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "geminiKey")
    keyDraft = ""
  }

  func toggle(frame: @escaping @MainActor @Sendable () -> UIImage?) async {
    if isLive {
      stop()
      status = "Jarvis est en pause."
      return
    }
    if apiKey.isEmpty {
      showKeyPrompt = true
      return
    }
    guard await JarvisLive.requestMic() else {
      status = "Autorise le micro pour Jarvis dans Réglages."
      return
    }
    isLive = true
    UserDefaults.standard.set(true, forKey: "jarvisLive")
    transcript = ""
    newTurn = true
    let session = JarvisLive(apiKey: apiKey) { [weak self] event in
      Task { @MainActor in self?.handle(event) }
    }
    live = session
    videoTask = Task { [weak self] in
      var lastImage: UIImage?
      var lastFresh = Date()
      var cameraOn = true
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, self.isLive else { return }
        let now = Date()
        if let image = frame(), image !== lastImage {
          lastImage = image
          lastFresh = now
          if !cameraOn {
            cameraOn = true
            self.live?.sendNote("[Info système " + Self.timeLabel(now) + "] La caméra est de nouveau active : les images sont en direct.")
          }
          let stamped = Self.stamp(image, label: Self.timeLabel(now))
          if let jpeg = stamped.jpegData(compressionQuality: 0.5) {
            self.live?.sendVideo(jpeg)
          }
        } else if cameraOn, now.timeIntervalSince(lastFresh) > 3 {
          cameraOn = false
          self.live?.sendNote("[Info système " + Self.timeLabel(now) + "] La caméra est coupée. La dernière image date de " + Self.timeLabel(lastFresh) + ". Tu ne vois plus rien en direct.")
        }
        self.debug = self.live?.debugLine ?? ""
      }
    }
    await session.start()
  }

  func stop() {
    videoTask?.cancel()
    videoTask = nil
    live?.stop()
    live = nil
    isLive = false
    UserDefaults.standard.set(false, forKey: "jarvisLive")
  }

  private func handle(_ event: JarvisEvent) {
    switch event {
    case .status(let text):
      status = text
    case .failed(let text):
      stop()
      status = text
    case .said(let text):
      if newTurn {
        transcript = ""
        newTurn = false
      }
      transcript += text
    case .turnComplete, .interrupted:
      newTurn = true
    }
  }
}

extension CameraView {
  @ViewBuilder
  var jarvisPanel: some View {
    if viewModel.isStreaming {
      VStack(spacing: 8) {
        if jarvis.isLive || !jarvis.status.isEmpty {
          VStack(spacing: 4) {
            Text(jarvis.status)
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(Color.white.opacity(0.8))
            if !jarvis.debug.isEmpty {
              Text(jarvis.debug)
                .font(.system(size: 10))
                .foregroundStyle(Color.white.opacity(0.6))
            }
            if !jarvis.transcript.isEmpty {
              Text(jarvis.transcript)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .lineLimit(5)
            }
          }
          .multilineTextAlignment(.center)
          .padding(10)
          .frame(maxWidth: .infinity)
          .background(.ultraThinMaterial)
          .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        HStack(spacing: 10) {
          Button {
            let vm = viewModel
            Task { await jarvis.toggle(frame: { vm.currentVideoFrame }) }
          } label: {
            Label(jarvis.isLive ? "Arrêter Jarvis" : "Parler à Jarvis", systemImage: jarvis.isLive ? "stop.fill" : "waveform")
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(.white)
              .frame(maxWidth: .infinity)
              .frame(height: 50)
              .background(jarvis.isLive ? Color.red.opacity(0.6) : Color.blue.opacity(0.6))
              .clipShape(Capsule())
          }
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
}
