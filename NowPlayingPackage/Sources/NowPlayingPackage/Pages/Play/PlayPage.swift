//
//  PlayPage.swift
//  NowPlayingPackage
//
//  Created by Yuya Oka on 2026/03/04.
//

import CommonModule
import ComposableArchitecture
import DependenciesInterfaces
import SFSafeSymbols
import SwiftUI

@Reducer
public struct PlayFeature: Sendable {
  // MARK: - Destination
  @Reducer
  public enum Destination {
    case setting(SettingFeature)
    case tweet(TweetFeature)
    case post(PostFeature)
    case toot(TootFeature)
    case alert(AlertState<Alert>)

    // MARK: - Alert
    @CasePathable
    public enum Alert: Equatable {
      case close
    }
  }

  // MARK: - State
  @ObservableState
  public struct State: Equatable {
    public var isPurchasedHideAds: Bool
    public var artworkImage: UIImage?
    public var songName: String?
    public var artistName: String?
    public var album: String?
    public var isPlaying = false
    public var bannerAdUnitID: String?
    public var backgroundColor: UIColor = .black.withAlphaComponent(0.7)
    public var isPortrait = false // 開くときは縦持ち状態が基本だと想定される
    @Presents public var destination: Destination.State?
  }

  // MARK: - Action
  public enum Action {
    case onAppear
    case backward
    case togglePlayback
    case forward
    case showSetting
    case changedIsPortrait(Bool)
    case showPost(SocialService)
    case destination(PresentationAction<Destination.Action>)
    case internalAction(InternalAction)

    // MARK: - InternalAction
    @CasePathable
    public enum InternalAction {
      case authorizationSuccess
      case authorizationFailure(String)
      case applyNowPlayingItem(any MediaItemProtocol)
      case requestArtwork(any MediaItemProtocol)
      case applyArtwork(UIImage, UIColor)
      case changedIsPlaying(Bool)
      case captureScreen(SocialService, [TwitterAccount], [BlueskyAccount], [MastodonAccount])
      case emptyPostTicket
      case emptySNSAccounts(SocialService)
      case showTweet([TwitterAccount], UIImage)
      case showPost([BlueskyAccount], UIImage)
      case showToot([MastodonAccount], UIImage)
    }
  }

  // MARK: - Dependency
  @Dependency(\.adUnit)
  private var adUnit
  @Dependency(\.analytics)
  private var analytics
  @Dependency(\.averageColor)
  private var averageColor
  @Dependency(\.device)
  private var device
  @Dependency(\.mediaPlayer)
  private var mediaPlayer
  @Dependency(\.imageRenderer)
  private var imageRenderer
  @Dependency(\.mainQueue)
  private var mainQueue
  @Dependency(\.secureKeyValueStore)
  private var secureKeyValueStore

  // MARK: - Body
  public var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .onAppear:
        if !state.isPurchasedHideAds {
          state.bannerAdUnitID = adUnit.playerBottomBannerAdUnitID()
        }
        return .merge(
          // MediaPlayer
          .run(
            operation: { send in
              try await mediaPlayer.requestAuthorization()
              await send(.internalAction(.authorizationSuccess))
              await analytics.setUserProperty(.musicLibraryAccess(true))
            },
            catch: { error, send in
              guard let error = error as? MediaPlayerClient.Error else { return }
              await analytics.setUserProperty(.musicLibraryAccess(false))
              switch error {
              case .denied:
                await send(.internalAction(.authorizationFailure(String(localized: .accessToTheMusicLibraryWasDenied))))
                await analytics.logEvent(.deniedMusicLibrary)
              case .restricted:
                await send(.internalAction(.authorizationFailure(String(localized: .accessToTheMusicLibraryIsRestricted))))
              }
            },
          ),
          .run(
            operation: { send in
              for await orientation in try await device.streamOrientation() {
                // Portraitのみの対応としているので外画面は対応しなくてよい
                // 内部ディスプレイのときは横持ちが縦持ちと判断される
                let isPortrait = orientation.isLandscape
                await send(.changedIsPortrait(isPortrait))
              }
            },
          ),
        )
      case .backward:
        return .run(
          operation: { _ in
            try await mediaPlayer.backward()
          },
        )
      case .togglePlayback:
        return .run(
          operation: { _ in
            try await mediaPlayer.playback()
          },
        )
      case .forward:
        return .run(
          operation: { _ in
            try await mediaPlayer.forward()
          },
        )
      case .showSetting:
        state.destination = .setting(.init())
        return .none
      case let .changedIsPortrait(isPortrait):
        state.isPortrait = isPortrait
        return .none
      case let .showPost(socialService):
        switch socialService {
        case .twitter:
          return .run(
            operation: { send in
              // アカウント数確認
              let twitterAccounts = try await secureKeyValueStore.getTwitterAccounts()
              guard !twitterAccounts.isEmpty else {
                await send(.internalAction(.emptySNSAccounts(.twitter)))
                return
              }
              // 投稿チケット数確認
              let availablePostTicket = try await secureKeyValueStore.getAvailablePostTicket()
              if availablePostTicket.remainingFreeCount + availablePostTicket.remainingPurchasedCount == 0 {
                await send(.internalAction(.emptyPostTicket))
                return
              }
              await send(.internalAction(.captureScreen(socialService, twitterAccounts, [], [])))
            },
          )
        case .bluesky:
          return .run(
            operation: { send in
              // アカウント数確認
              let blueskyAccounts = try await secureKeyValueStore.getBlueskyAccounts()
              guard !blueskyAccounts.isEmpty else {
                await send(.internalAction(.emptySNSAccounts(.bluesky)))
                return
              }
              await send(.internalAction(.captureScreen(socialService, [], blueskyAccounts, [])))
            },
          )
        case .mastodon:
          return .run(
            operation: { send in
              // アカウント数確認
              let mastodonAccounts = try await secureKeyValueStore.getMastodonAccounts()
              guard !mastodonAccounts.isEmpty else {
                await send(.internalAction(.emptySNSAccounts(.mastodon)))
                return
              }
              await send(.internalAction(.captureScreen(socialService, [], [], mastodonAccounts)))
            },
          )
        }
      case .destination(.presented(.setting(.delegate(.hideAds)))):
        state.isPurchasedHideAds = true
        state.bannerAdUnitID = nil
        return .none
      case .destination:
        return .none
      case .internalAction(.authorizationSuccess):
        state.songName = String(localized: .loading)
        state.artistName = ""
        return .merge(
          .run(
            operation: { send in
              for await nowPlayingItem in try await mediaPlayer.nowPlayingItem() {
                guard let nowPlayingItem else { continue }
                await send(.internalAction(.applyNowPlayingItem(nowPlayingItem)))
              }
            },
          ),
          .run(
            operation: { send in
              for await isPlaying in try await mediaPlayer.playbackState() {
                await send(.internalAction(.changedIsPlaying(isPlaying)))
              }
            },
          )
        )
      case let .internalAction(.authorizationFailure(title)):
        state.destination = .alert(
          AlertState(
            title: {
              TextState(title)
            },
            actions: {
              ButtonState(
                role: .cancel,
                label: {
                  TextState(.close)
                },
              )
            },
          )
        )
        return .none
      case let .internalAction(.applyNowPlayingItem(mediaItem)):
        state.songName = mediaItem.title
        state.artistName = mediaItem.artist
        state.album = mediaItem.albumTitle
        return .send(.internalAction(.requestArtwork(mediaItem)))
      case let .internalAction(.requestArtwork(mediaItem)):
        return .run(
          operation: { send in
            if let image = try await mediaPlayer.getNowPlayingArtwork(mediaItem) {
              let averageColor = try averageColor.make(image)
              await send(.internalAction(.applyArtwork(image, averageColor)))
            }
          },
        )
      case let .internalAction(.applyArtwork(image, averageColor)):
        state.artworkImage = image
        state.backgroundColor = averageColor
        return .none
      case let .internalAction(.changedIsPlaying(isPlaying)):
        state.isPlaying = isPlaying
        return .none
      case let .internalAction(.captureScreen(socialService, twitterAccounts, blueskyAccounts, mastodonAccounts)):
        return .run(
          operation: { send in
            // Menuを閉じるためメインスレッドで待機する
            try await mainQueue.sleep(for: .milliseconds(300))
            let capturedImage = try await imageRenderer.image()
            switch socialService {
            case .twitter:
              await send(.internalAction(.showTweet(twitterAccounts, capturedImage)))
            case .bluesky:
              await send(.internalAction(.showPost(blueskyAccounts, capturedImage)))
            case .mastodon:
              await send(.internalAction(.showToot(mastodonAccounts, capturedImage)))
            }
          },
        )
      case .internalAction(.emptyPostTicket):
        state.destination = .alert(
          AlertState(
            title: {
              TextState(.noPostingTicketsAvailable)
            },
            actions: {
              ButtonState(
                action: .close,
                label: {
                  TextState(.close)
                },
              )
            },
            message: {
              TextState(.fromTheBottomLeftSettingsButtonSelectPaidContentAndEitherWatchAnAdOrPurchasePostingTickets)
            },
          )
        )
        return .run(
          operation: { _ in
            await analytics.logEvent(.emptyPostTicket)
          },
        )
      case let .internalAction(.emptySNSAccounts(socialService)):
        let name = socialService.rawValue
        state.destination = .alert(
          AlertState(
            title: {
              TextState(.noAccountIsConfigured(name))
            },
            message: {
              TextState(.fromTheBottomLeftSettingsButtonGoToSettingsAccountManagementAuthenticateUsingTheTopLeftButton(name))
            },
          )
        )
        return .run(
          operation: { _ in
            await analytics.logEvent(.emptySocialServiceAccount(socialService))
          },
        )
      case let .internalAction(.showTweet(twitterAccounts, capturedImage)):
        guard let songName = state.songName,
              songName != String(localized: .loading),
              let artistName = state.artistName else {
          state.destination = .alert(
            AlertState(
              title: {
                TextState(.failedToRetrieveTheInformationRequiredForPosting)
              },
              message: {
                TextState(.songTitleAndArtistNameCouldNotBeRetrieved)
              },
            )
          )
          return .none
        }
        state.destination = .tweet(
          .init(
            twitterAccounts: twitterAccounts,
            title: songName,
            artist: artistName,
            album: state.album,
            artwork: state.artworkImage,
            capturedImage: capturedImage,
          )
        )
        return .none
      case let .internalAction(.showPost(blueskyAccounts, capturedImage)):
        guard let songName = state.songName,
              songName != String(localized: .loading),
              let artistName = state.artistName else {
          state.destination = .alert(
            AlertState(
              title: {
                TextState(.failedToRetrieveTheInformationRequiredForPosting)
              },
              message: {
                TextState(.songTitleAndArtistNameCouldNotBeRetrieved)
              },
            )
          )
          return .none
        }
        state.destination = .post(
          .init(
            blueskyAccounts: blueskyAccounts,
            title: songName,
            artist: artistName,
            album: state.album,
            artwork: state.artworkImage,
            capturedImage: capturedImage,
          )
        )
        return .none
      case let .internalAction(.showToot(mastodonAccounts, capturedImage)):
        guard let songName = state.songName,
              songName != String(localized: .loading),
              let artistName = state.artistName else {
          state.destination = .alert(
            AlertState(
              title: {
                TextState(.failedToRetrieveTheInformationRequiredForPosting)
              },
              message: {
                TextState(.songTitleAndArtistNameCouldNotBeRetrieved)
              },
            )
          )
          return .none
        }
        state.destination = .toot(
          .init(
            mastodonAccounts: mastodonAccounts,
            title: songName,
            artist: artistName,
            album: state.album,
            artwork: state.artworkImage,
            capturedImage: capturedImage,
          )
        )
        return .none
      case .internalAction:
        return .none
      }
    }
    .ifLet(\.$destination, action: \.destination)
  }
}

// MARK: - PlayFeature.Destination.State Equatable
extension PlayFeature.Destination.State: Equatable {}

// MARK: - PlayFeature.Destination.CaseScope
public extension PlayFeature.Destination.CaseScope {
  static var _allCaseKeyPaths: [PartialCaseKeyPath<PlayFeature.Destination.CaseScope>] {
    [\.setting, \.tweet, \.post, \.toot, \.alert]
  }

  var `case`: PartialCaseKeyPath<PlayFeature.Destination.CaseScope> {
    switch self {
    case .setting:
      \.setting
    case .tweet:
      \.tweet
    case .post:
      \.post
    case .toot:
      \.toot
    case .alert:
      \.alert
    }
  }
}

public struct PlayPage: View {
  // MARK: - Properties
  @Bindable public var store: StoreOf<PlayFeature>

  @Environment(\.colorScheme)
  private var colorScheme
  @Environment(\.horizontalSizeClass)
  private var horizontalSizeClass
  @Environment(\.verticalSizeClass)
  private var verticalSizeClass

  // MARK: - Body
  public var body: some View {
    SheetOrFullScreenCoverWrap(
      content: {
        content
          .ignoresSafeArea(.keyboard, edges: .bottom)
          .background {
            Color(store.backgroundColor)
              .ignoresSafeArea(.all)
              .animation(.easeInOut, value: store.backgroundColor)
          }
      },
      item: $store.scope(\.destination, action: \.destination).setting,
      sheet: { store in
        SettingPage(store: store)
      },
    )
    .task {
      store.send(.onAppear)
    }
    .sheet(item: $store.scope(\.destination, action: \.destination).tweet) { store in
      TweetPage(store: store)
    }
    .sheet(item: $store.scope(\.destination, action: \.destination).post) { store in
      PostPage(store: store)
    }
    .sheet(item: $store.scope(\.destination, action: \.destination).toot) { store in
      TootPage(store: store)
    }
    .alert(
      $store.scope(\.destination, action: \.destination).alert,
      action: { action in
        if let action {
          store.send(.destination(.presented(.alert(action))))
        }
      },
    )
    .analyticsScreen(screenName: .play)
  }

  @ViewBuilder private var content: some View {
    if #available(iOS 27.1, *),
       horizontalSizeClass == .regular && verticalSizeClass == .regular {
      arrangementContent
    } else {
      VStack(alignment: .center, spacing: 0) {
        Spacer()
          .frame(minHeight: 12, maxHeight: 36)
        VStack(alignment: .center, spacing: 16) {
          artworkImage
          songInfo
        }
        Spacer()
          .frame(minHeight: 12, maxHeight: 36)
        controlButtons
        Spacer()
      }
      .frame(maxHeight: .infinity)
      .safeAreaInset(edge: .bottom, alignment: .center, spacing: 0) {
        VStack(alignment: .center, spacing: 12) {
          bottomTools
          bottomBanner
        }
      }
    }
  }

  @available(iOS 27.1, *)
  @ViewBuilder private var arrangementContent: some View {
    if store.isPortrait {
      PlayVerticalArrangementView(
        artwork: {
          artworkImage
        },
        songInfo: {
          songInfo
        },
        controlButtons: {
          controlButtons
        },
        bottomTools: {
          VStack(alignment: .center, spacing: 12) {
            bottomTools
            bottomBanner
          }
        },
      )
    } else {
      PlayHorizontalArrangementView(
        artwork: {
          artworkImage
        },
        songInfo: {
          songInfo
        },
        controlButtons: {
          controlButtons
        },
        bottomTools: {
          VStack(alignment: .center, spacing: 12) {
            bottomTools
            bottomBanner
          }
        },
      )
    }
  }

  private var artworkImage: some View {
    Group {
      if let artworkImage = store.artworkImage {
        Image(uiImage: artworkImage)
          .resizable()
          .scaledToFit()
          .clipShape(RoundedRectangle(cornerRadius: 12))
          .shadow(color: colorScheme == .dark ? .white.opacity(0.7) : .black.opacity(0.4), radius: 8)
      } else {
        Image(systemSymbol: .musicQuarternote3)
          .resizable()
          .scaledToFit()
          .foregroundStyle(.white)
      }
    }
    .scaleEffect(x: store.isPlaying ? 1 : 0.8, y: store.isPlaying ? 1 : 0.8)
    .animation(.spring(response: 0.3, dampingFraction: store.isPlaying ? 0.5 : 0.6), value: store.isPlaying)
    .padding(12)
  }

  private var songInfo: some View {
    VStack(alignment: .center, spacing: 8) {
      ScrollFlowText(
        text: store.songName ?? String(localized: .songTitle),
        textColor: .white,
        font: .boldSystemFont(ofSize: 20)
      )
      ScrollFlowText(
        text: store.artistName ?? String(localized: .artistName),
        textColor: .white.withAlphaComponent(0.7),
        font: .systemFont(ofSize: 17, weight: .semibold)
      )
    }
    .padding(.horizontal, 36)
  }

  private var controlButtons: some View {
    HStack(alignment: .center, spacing: 40) {
      backwardButton
      playbackButton
      forwardButton
    }
  }

  private var backwardButton: some View {
    Button(
      action: {
        store.send(.backward)
      },
      label: {
        Image(systemSymbol: .backwardFill)
          .resizable()
          .foregroundStyle(.white)
      }
    )
    .buttonStyle(.pressScale)
    .padding(.horizontal, 8)
    .padding(.vertical, 12)
    .frame(width: 54, height: 54)
  }

  private var playbackButton: some View {
    Button(
      action: {
        store.send(.togglePlayback)
      },
      label: {
        Image(systemSymbol: store.isPlaying ? .pauseFill : .playFill)
          .resizable()
          .scaledToFit()
          .foregroundStyle(.white)
      }
    )
    .buttonStyle(.pressScale)
    .frame(width: 62, height: 62)
  }

  private var forwardButton: some View {
    Button(
      action: {
        store.send(.forward)
      },
      label: {
        Image(systemSymbol: .forwardFill)
          .resizable()
          .foregroundStyle(.white)
      }
    )
    .buttonStyle(.pressScale)
    .padding(.horizontal, 8)
    .padding(.vertical, 12)
    .frame(width: 54, height: 54)
  }

  private var bottomTools: some View {
    HStack(alignment: .center, spacing: 0) {
      settingButton
      Spacer()
      postButton
    }
    .padding(.horizontal, 16)
    .frame(height: 56)
  }

  private var settingButton: some View {
    Button(
      action: {
        store.send(.showSetting)
      },
      label: {
        Image(systemSymbol: .gear)
          .resizable()
          .scaledToFit()
          .padding(8)
          .foregroundStyle(.gray)
      },
    )
    .shadow(color: .black.opacity(0.4), radius: 0.8)
    .modifier { view in
      if #available(iOS 26.0, *) {
        view.glassEffect(.regular.interactive())
      } else {
        view
      }
    }
  }

  private var postButton: some View {
    PostPlusButton(
      twitterAction: {
        store.send(.showPost(.twitter))
      },
      blueskyAction: {
        store.send(.showPost(.bluesky))
      },
      mastodonAction: {
        store.send(.showPost(.mastodon))
      },
    )
  }

  @ViewBuilder private var bottomBanner: some View {
    if !store.isPurchasedHideAds, let adUnitID = store.bannerAdUnitID {
      VStack(alignment: .center, spacing: 8) {
        Divider()
        Text(.advertisement)
          .font(.caption)
          .fontWeight(.thin)
        PlayerBottomAdBanner(adUnitID: adUnitID)
      }
      .background(Color(.systemGray6))
    }
  }
}

#Preview("Show AdBanner") {
  PlayPage(
    store: .init(
      initialState: PlayFeature.State(
        isPurchasedHideAds: false,
      ),
      reducer: {
        PlayFeature()
      },
    ),
  )
}

#Preview("Hide AdBanner") {
  PlayPage(
    store: .init(
      initialState: PlayFeature.State(
        isPurchasedHideAds: true,
      ),
      reducer: {
        PlayFeature()
      },
    ),
  )
}
