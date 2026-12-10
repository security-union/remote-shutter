//
//  LobbyViewController.swift
//  RemoteShutter
//
//  Created by Dario on 10/7/15.
//  Copyright © 2020 Security Union LLC. All rights reserved.
//

import UIKit
import SwiftUI


/**
     Role picker allows the user to select whether the current device want's to be the camera or the monitor.

    It is important to mention that the session is the actor that coordinates this modes internally.

    One neat feature is that if two devices are connected and both are in the RolePickerController, when device1 selects a role, say Camera, RemoteCamSession will inform device2 about the choice, so that it becomes the Monitor.
*/

public class RolePickerController: UIViewController {

    private var swiftUIHostingController: UIHostingController<RolePickerView>?

    override public func viewDidLoad() {
        super.viewDidLoad()
        setupSwiftUIView()
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.isNavigationBarHidden = false
        navigationController?.navigationBar.prefersLargeTitles = true
        navigationItem.title = NSLocalizedString("Pick a role", comment: "")

        let help = UIBarButtonItem(
            image: UIImage(systemName: "questionmark.circle"),
            style: .plain,
            target: self,
            action: #selector(showHelpModal)
        )
        let settings = UIBarButtonItem(
            image: UIImage(systemName: "gearshape"),
            style: .plain,
            target: self,
            action: #selector(showSettings)
        )
        settings.accessibilityLabel = NSLocalizedString("Settings", comment: "")
        // The first item sits rightmost.
        navigationItem.rightBarButtonItems = [settings, help]
        navigationItem.rightBarButtonItems?.forEach { $0.tintColor = UIColor(AppTheme.accent) }
    }

    // MARK: - SwiftUI Setup

    private func setupSwiftUIView() {
        let rolePickerView = RolePickerView(
            onCamera: { [weak self] in
                self?.becomeCamera()
            },
            onRemote: { [weak self] in
                self?.becomeMonitor()
            },
            onWatchRemote: { [weak self] in
                self?.becomeWatchRemote()
            },
            onLibrary: { [weak self] in
                self?.showLibrary()
            }
        )

        swiftUIHostingController = embedSwiftUIView(rolePickerView)
    }

    // MARK: - Navigation

    @objc private func showHelpModal() {
        presentHelpSheet()
    }

    /// Settings before picking a role: name the device, buy, restore.
    @objc private func showSettings() {
        let ctrl = UIHostingController(rootView: SettingsView())
        ctrl.modalPresentationStyle = .pageSheet
        present(ctrl, animated: true)
    }

    /// The multi-angle player comes with the max-cameras pack and with Pro;
    /// without either, the row leads to where they are sold.
    func showLibrary() {
        guard StoreManager.shared.hasMaxCamerasFeature() else { return showSettings() }
        navigationController?.pushViewController(LibraryViewController(), animated: true)
    }

    func becomeMonitor() {
        let scanner = DeviceScannerViewController(role: .monitor)
        navigationController?.pushViewController(scanner, animated: true)
    }

    func becomeWatchRemote() {
        #if targetEnvironment(macCatalyst)
        // No WatchConnectivity on the Mac; the role-picker row is already
        // hidden (watchPaired stays false), this guards the seam itself.
        return
        #else
        checkCameraPermissionsForWatchRemote()
        #endif
    }

    private func checkCameraPermissionsForWatchRemote() {
        let permissionManager = PermissionManager.shared
        permissionManager.updatePermissionStatuses()

        if permissionManager.isCameraRoleReady {
            let watchRemote = WatchRemoteCameraController()
            navigationController?.pushViewController(watchRemote, animated: true)
        } else if permissionManager.areCameraAndPhotosDenied {
            showCameraPermissionsModal(permissionType: .denied)
        } else {
            showWatchRemotePermissionsModal()
        }
    }

    private func showWatchRemotePermissionsModal() {
        let permissionView = CameraPermissionsView(
            permissionType: .initial,
            onAllow: { [weak self] in
                self?.dismiss(animated: true) {
                    PermissionManager.shared.requestCameraRolePermissions { [weak self] granted in
                        DispatchQueue.main.async {
                            if granted {
                                let watchRemote = WatchRemoteCameraController()
                                self?.navigationController?.pushViewController(watchRemote, animated: true)
                            } else {
                                self?.showCameraPermissionsModal(permissionType: .denied)
                            }
                        }
                    }
                }
            },
            onOpenSettings: { [weak self] in
                self?.dismiss(animated: true) {
                    PermissionManager.shared.openAppSettings()
                }
            }
        )

        let hostingController = UIHostingController(rootView: permissionView)
        hostingController.modalPresentationStyle = .fullScreen
        present(hostingController, animated: true)
    }

    func becomeCamera() {
        checkCameraPermissionsAndProceed()
    }

    private func checkCameraPermissionsAndProceed() {
        let permissionManager = PermissionManager.shared
        permissionManager.updatePermissionStatuses()

        if permissionManager.isCameraRoleReady {
            let scanner = DeviceScannerViewController(role: .camera)
            navigationController?.pushViewController(scanner, animated: true)
        } else if permissionManager.areCameraAndPhotosDenied {
            showCameraPermissionsModal(permissionType: .denied)
        } else {
            showCameraPermissionsModal(permissionType: .initial)
        }
    }

    private func showCameraPermissionsModal(permissionType: CameraPermissionsView.PermissionType) {
        let permissionView = CameraPermissionsView(
            permissionType: permissionType,
            onAllow: { [weak self] in
                self?.dismiss(animated: true) {
                    self?.requestPermissionsAndProceed()
                }
            },
            onOpenSettings: { [weak self] in
                self?.dismiss(animated: true) {
                    PermissionManager.shared.openAppSettings()
                }
            }
        )

        let hostingController = UIHostingController(rootView: permissionView)
        hostingController.modalPresentationStyle = .fullScreen
        present(hostingController, animated: true)
    }

    private func requestPermissionsAndProceed() {
        PermissionManager.shared.requestCameraRolePermissions { [weak self] granted in
            DispatchQueue.main.async {
                if granted {
                    let scanner = DeviceScannerViewController(role: .camera)
                    self?.navigationController?.pushViewController(scanner, animated: true)
                } else {
                    self?.showCameraPermissionsModal(permissionType: .denied)
                }
            }
        }
    }

}
