;;; init.el --- 用 Doom 配置启动 Neomacs 的 shim -*- lexical-binding: t; -*-
;;
;; Neomacs 不执行 GNU 的 `startup--load-user-init-file'，而 Doom 的 early-init
;; 正是靠 advice 这个函数把 user-init-file 改到 `.local/etc/@/init.<ver>.el'。
;; 结果：Doom 内核能从 early-init 起来，但 `~/.doom.d/config.el' 永远不执行。
;;
;; 顺序很关键，和 Doom 在 GNU 下的启动顺序保持一致：
;;   先字体 -> doom-startup -> fonts -> theme -> UI hook
;; UI hook 必须最后跑：`koishi' 主题会重置 mode-line 等 face，先跑会被冲掉，
;; 表现就是 modeline/行号不跟随 `doom-font`，看起来“缩放不对”。

;;; 0. 字号
;; GNU 的 `doom-font :size 24' 在 XWayland 的有效缩放下，物理上约
;; 18.3px/字符；Neomacs 原生 Wayland 1.75 会把逻辑字号乘 1.75，同样的
;; 24px 会变成 ~24.3px/字符，看起来比 GNU 大 1.3 倍。
;;
;; 所以 Neomacs 侧使用一个独立的逻辑字号（默认 18），由 nix 的
;; `internal.neomacs.font-size' 通过 NEOMACS_FONT_SIZE 传入。这个值不要
;; 再按 `frame-scale-factor' 折算：Neomacs 渲染时自己会乘。
(defvar neomacs-font-size
  (let ((s (ignore-errors
             (string-to-number (or (getenv "NEOMACS_FONT_SIZE") "")))))
    (if (and (numberp s) (> s 0)) s 18)))

;;; 1. 先套一遍字体
;; Doom 启动要几秒，这一步保证第一帧就是正确字体，而不是默认脸/方块。
(set-face-attribute 'default nil
                    :font (font-spec :family "JetBrainsMono Nerd Font"
                                     :size neomacs-font-size))
(set-face-attribute 'variable-pitch nil :family "DejaVu Sans")

(defun neomacs--apply-cjk-fontset ()
  "把 CJK 字形交给 Noto Sans CJK SC，字号比西文小一号。"
  (let ((cjk-font (font-spec :family "Noto Sans CJK SC"
                             :size (max 1 (- neomacs-font-size 2)))))
    (dolist (target '(han kana hangul cjk-misc
                           (#x3000 . #x303F)     ; 中文标点 、。〈〉「」
                           (#xFF00 . #xFFEF)))   ; 全角 ：？！（）
      (set-fontset-font "fontset-default" target cjk-font))))

(neomacs--apply-cjk-fontset)

;;; 2. Doom 兼容修补
;; Neomacs 安装的客户端二进制叫 `neomacsclient'（与 neomacs 同目录）。
;; `with-editor' 默认只找 `emacsclient'，会先命中 PATH 里 GNU Emacs 的
;; 32.0.50 客户端；版本（31.1 vs 32.0.50）不匹配后报
;;   "Cannot determine a suitable Emacsclient"
;; 并把 `with-editor-emacsclient-executable' 留成 nil。
;;
;; 不能只 `setq emacsclient-program-name'：用户的 `~/.doom.d/kubed.el` 会把它
;; 覆盖回 GNU 的绝对路径。直接 advice 定位函数，强制返回 Neomacs 自带的客户端。
(ignore-errors
  (advice-add 'with-editor-locate-emacsclient :override
              (lambda () (expand-file-name "emacsclient" invocation-directory))))

;; Neomacs 自带的 `markdown-ts-mode' 没有 autoload，而用户的
;; `~/.doom.d/default.el' 把 `markdown-mode' remap 到了它。不 require 的话
;; 打开 .md 会报
;;   "Ignoring unknown mode 'markdown-mode' (remapped to `markdown-ts-mode')"
;; 并停在 `fundamental-mode'（看起来像 markdown 渲染坏了）。
;; 语法和 grammar 都可用（`treesit-ready-p' 为 t），提前加载即可。
(ignore-errors (require 'markdown-ts-mode nil t))

(when (fboundp 'doom-version)
  ;; 个别包仍按 Doom v2 把 `doom-version' 当变量读；v3 里它是函数。
  (setq doom-version (doom-version)))

;; org-roam 的 emacsql 原生模块按 GNU Emacs 32 的 ABI 编译，Neomacs（31.1）
;; 加载不了，DB autosync 会抛 (emacsql-error sqlitep nil) 并中断启动。
;; 关掉 DB 同步；节点查找、捕获等不依赖 sqlite 的功能仍可用。
(ignore-errors (advice-add 'org-roam-db-autosync-mode :override #'ignore))
(ignore-errors (advice-add 'org-roam-db-sync :override #'ignore))

;;; 3. 加载 Doom 为当前 Emacs 生成的 init（GNU 下由 early-init 的 advice 完成）
;; 启动脚本已经为 Neomacs 的版本补了 `init.<ver>.el' 链接，Doom 的 early-init
;; 通常已经加载过它；用 `doom--startup-modules' 是否已定义判断，避免重复加载
;; 导致 `doom-startup-functions' 里挂两份、config.el 执行两次。
(unless (fboundp 'doom--startup-modules)
  (let* ((doom-dir (expand-file-name "~/.config/emacs.doom/"))
         (init-dir (expand-file-name ".local/etc/@/" doom-dir))
         ;; Doom 为每个 Emacs 版本生成一份 init，里面写死了对应的
         ;; straight/build-<version> 路径。必须优先用与当前版本匹配的那份，
         ;; 否则会用 GNU 的 build-32.0.50，编译结果就分不开。
         (own-init (expand-file-name (format "init.%s.el" emacs-version)
                                     init-dir))
         (init-files
          (and (file-directory-p init-dir)
               (sort (directory-files init-dir t "\\`init\\.[0-9.]+el\\'")
                     #'string>))))
    (when-let* ((init-file (if (file-exists-p own-init)
                               own-init
                             (car init-files))))
      (load init-file nil 'nomessage))))

;;; 4. 跑 Doom 的启动链：模块 + `~/.doom.d/config.el'
(condition-case err
    (when (fboundp 'doom-startup)
      (doom-startup))
  (error (message "neomacs: doom-startup failed: %s" (error-message-string err))))

;; Doom 的 `config.el' 把 `doom-font' 设成 24；统一覆盖成 Neomacs 的逻辑字号，
;; 再让 Doom 自己的 `doom-init-fonts-h' 应用。
(when (and (boundp 'doom-font) doom-font)
  (let ((family (ignore-errors (font-get doom-font :family))))
    (when family
      (setq doom-font (font-spec :family family :size neomacs-font-size)))))

;;; 5. 补跑 GNU 下由 after-init-hook / window-setup-hook 触发的初始化
;; 顺序同 Doom：字体(-100) -> 主题(-90) -> UI hook（最后）。
;; 不调用 `doom-init-ui-h'：它会再跑 dashboard/persp/popup 等 Neomacs 下不稳定
;; 的钩子（实测会卡住），我们只需要 UI face 跟随字号。
(dolist (fn '((lambda () (doom-init-fonts-h t))
              doom-init-theme-h
              ;; `koishi' 主题会把 default 的 :font 换成空 font-spec，重设一次。
              (lambda () (when (and (boundp 'doom-font) doom-font)
                      (set-face-attribute 'default nil :font doom-font)))
              (lambda () (when (fboundp 'my/sync-ui-fonts-h) (my/sync-ui-fonts-h)))))
  (condition-case err
      (funcall fn)
    (error (message "neomacs: %S failed: %s" fn (error-message-string err)))))

(defun neomacs--sync-ui-faces ()
  "把 UI face 钉到 `default' 的绝对字族/字号。
`~/.doom.d/config.el' 的 `my/sync-ui-fonts-h' 用的是相对 `:height 1.0'，
Neomacs 对相对高度的解释与 GNU 不同，会让 modeline/行号缩放错位。"
  (let ((family (face-attribute 'default :family))
        (height (face-attribute 'default :height)))
    (dolist (face '(mode-line mode-line-inactive mode-line-active
                    header-line line-number line-number-current-line tab-line
                    doom-modeline doom-modeline-buffer-path doom-modeline-buffer-file
                    doom-modeline-buffer-modified doom-modeline-project-name
                    doom-modeline-vcs doom-modeline-info solaire-mode-line-face
                    treemacs-file-face treemacs-directory-face treemacs-root-face))
      (when (facep face)
        (set-face-attribute face nil :family family :height height)))))

(neomacs--sync-ui-faces)

;;; 6. 收尾：主题/字体初始化可能重置 fontset，再套一次
(when (and (boundp 'doom-font) doom-font)
  (set-face-attribute 'default nil :font doom-font))
(neomacs--apply-cjk-fontset)

;;; 7. daemon 模式：给新 GUI frame 应用字体
;; daemon 启动时只有 TTY frame；GUI frame 由 `neomacsclient --create-frame'
;; 创建，`after-make-frame-functions' 触发时 surface 还没配置好，所以延后
;; 0.4s 再套字体。`server-after-make-frame-hook' 在 Neomacs 下不触发。
(defun neomacs--apply-frame-fonts (frame)
  "给 FRAME 应用 `doom-font'、CJK fontset 与 UI face。"
  (setq doom-font (font-spec :family "JetBrainsMono Nerd Font"
                             :size neomacs-font-size))
  (set-face-attribute 'default frame :font doom-font)
  (neomacs--apply-cjk-fontset)
  (neomacs--sync-ui-faces))

(defun neomacs--schedule-frame-fonts (frame)
  "延后给 FRAME 应用字体，等 surface 配置完成。"
  (run-with-timer 0.4 nil #'neomacs--apply-frame-fonts frame))

(add-hook 'after-make-frame-functions #'neomacs--schedule-frame-fonts)
