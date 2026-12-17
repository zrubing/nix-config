;;; init.el --- Neomacs 下的 Doom 运行时设置 -*- lexical-binding: t; -*-

;; --init-directory 已加载 Doom 及用户配置。让 Doom 的 UI 钩子负责主题和建窗。
;; dashboard 仍按变量读取版本，Doom v3 提供的是同名函数。
(when (and (fboundp 'doom-version) (not (boundp 'doom-version)))
  (setq doom-version (doom-version)))

;; with-editor 可能从用户配置中找到另一版本的 GNU emacsclient。
(setq with-editor-emacsclient-executable
      (expand-file-name "neomacsclient" invocation-directory))

;; 当前配置将 markdown-mode 映射到这个没有 autoload 的内置模式。
(require 'markdown-ts-mode nil t)

;; Neomacs 使用逻辑像素，保留用户字体族，按启动器指定的字号调整中西文。
(let ((size (string-to-number (or (getenv "NEOMACS_FONT_SIZE") ""))))
  (when (and (> size 0) (bound-and-true-p doom-font))
    (setq doom-font (font-spec :family (font-get doom-font :family) :size size))
    ;; 直接启动时 after-init-hook 已经跑完，首帧需要立即应用新字号。
    (when (display-graphic-p)
      (set-face-attribute 'default nil :font doom-font))
    (when (bound-and-true-p my/cjk-font)
      (setq my/cjk-font (font-spec :family (font-get my/cjk-font :family)
                                   :size (max 1 (- size 2))))
      (dolist (target '(han kana hangul cjk-misc (#x3000 . #x303F) (#xFF00 . #xFFEF)))
        (set-fontset-font "fontset-default" target my/cjk-font)))))
