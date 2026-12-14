;;;; SPDX-FileCopyrightText: Atlas Engineer LLC
;;;; SPDX-License-Identifier: BSD-3-Clause

(in-package :nyxt/mode/document)

(define-class outline-panel (panel-buffer)
  ((mapped-page
    nil
    :type (maybe buffer)
    :export nil
    :documentation "Page whose headings this panel lists.")
   (heading-ids
    '()
    :export nil
    :documentation "Nyxt identifiers of the listed headings, in list order.")
   (scroll-url
    nil
    :type (or null string)
    :export nil
    :documentation "URL the mapped page fetches when it scrolls.")
   (updating-p
    nil
    :type boolean
    :export nil
    :documentation "Whether a scroll update is in flight.")
   (pending-p
    nil
    :type boolean
    :export nil
    :documentation "Whether another scroll update should follow the one in flight.")
   (closed-p
    nil
    :type boolean
    :export nil
    :documentation "Whether this panel has been removed.")
   (load-handler
    nil
    :type (maybe hooks:handler)
    :export nil
    :documentation "Handler on the mapped page's `buffer-loaded-hook'.")
   (switch-handler
    nil
    :type (maybe hooks:handler)
    :export nil
    :documentation "Handler on the window's `window-set-buffer-hook'."))
  (:export-class-name-p t)
  (:export-accessor-names-p t)
  (:export-predicate-name-p t)
  (:metaclass user-class)
  (:documentation "Panel that lists the headings of the page beside it.
The headings are the ones `jump-to-heading' offers. Choosing one scrolls the
page to it. The heading at the top of the page is marked."))

(-> outline-mappable-p (t) boolean)
(defun outline-mappable-p (buffer)
  "Whether BUFFER is a page the outline can follow."
  (and (web-buffer-p buffer)
       (not (panel-buffer-p buffer))
       (not (dead-buffer-p buffer))))

(-> heading-depth (t) integer)
(defun heading-depth (element)
  "Return 1 through 6 for a heading ELEMENT, and 1 for anything else."
  (if (not (plump:element-p element))
      1
      (let ((tag (plump:tag-name element)))
        (or (and (= (length tag) 2)
                 (char-equal (char tag 0) #\h)
                 (let ((digit (digit-char-p (char tag 1))))
                   (and digit (<= 1 digit 6) digit)))
            1))))

(-> outline-indent (integer) integer)
(defun outline-indent (depth)
  "Return the left padding, in pixels, for a heading of DEPTH.
Depth 1 uses the list inset of 17 pixels. Each deeper level adds 17."
  (+ 17 (* 17 (max 0 (1- (max 1 depth))))))

(-> outline-current-index (list real &key (:slop real)
                                 (:view-height (or null real))
                                 (:scroll-height (or null real)))
    (maybe integer))
(defun outline-current-index (offsets scroll-y &key (slop 0) view-height scroll-height)
  "Return the index of the heading that contains SCROLL-Y.
OFFSETS are document Y positions from top to bottom. NIL is a heading that
could not be measured and is skipped. The last heading at or above SCROLL-Y,
plus SLOP, is current. When the page is scrolled to the bottom, the last
heading is current, because that heading may not be able to reach the top.
When the page is above every heading, the first one is current. NIL when
OFFSETS is empty."
  (when offsets
    (let ((limit (if (and view-height scroll-height
                          (>= (+ scroll-y view-height) (- scroll-height 4)))
                     most-positive-fixnum
                     (+ scroll-y slop)))
          (index 0)
          (found nil))
      (loop for offset in offsets
            for i from 0
            when (and (realp offset) (<= offset limit))
              do (setf index i
                       found t))
      (if found index 0))))

(-> outline-keywords (heading) string)
(defun outline-keywords (heading)
  "Return the keyword line `jump-to-heading' shows for HEADING."
  (format nil "~{~a~^ ~}"
          (mapcar (lambda (entry)
                    (if (consp entry) (car entry) entry))
                  (keywords heading))))

(-> outline-jump-url (outline-panel heading) string)
(defun outline-jump-url (panel heading)
  "Return the URL that scrolls PANEL's page to HEADING."
  (quri:render-uri
   (nyxt:lisp-url :buffer panel
                  :title "outline-jump"
                  :callback (lambda ()
                              (outline-jump panel heading)))))

(-> outline-jump (outline-panel heading) t)
(defun outline-jump (panel heading)
  "Scroll PANEL's page to HEADING."
  (when (and (not (closed-p panel))
             (not (dead-buffer-p panel))
             (eq (buffer heading) (mapped-page panel))
             (outline-mappable-p (mapped-page panel)))
    (handler-case (scroll-page-to-heading heading)
      (error (condition)
        (log:debug "Outline jump failed: ~a" condition))))
  nil)

(-> outline-rows (buffer) list)
(defun outline-rows (page)
  "Return the headings `jump-to-heading' would offer for PAGE.
Each row is the heading, its text, and its depth. Blank headings are omitted."
  (let ((rows nil))
    (handler-case
        (dolist (heading (get-headings :buffer page))
          (let ((text (str:collapse-whitespaces (str:trim (title heading)))))
            (unless (str:emptyp text)
              (push (list heading text (heading-depth (element heading))) rows))))
      (error (condition)
        (log:debug "Outline failed: ~a" condition)))
    (nreverse rows)))

(-> outline-scroll-url (outline-panel) string)
(defun outline-scroll-url (panel)
  "Return the URL the mapped page fetches when it scrolls."
  (quri:render-uri
   (nyxt:lisp-url :id "outline-scroll"
                  :buffer panel
                  :title "outline-scroll"
                  :callback (lambda () (outline-kick panel)))))

(defun outline-html (panel rows)
  "Return the outline list for ROWS."
  (spinneret:with-html-string
    (:nstyle
      `("ul.list > li.current > a"
        :background-color ,(panel-bar-background theme:theme)
        :backdrop-filter "saturate(180%) blur(20px)"
        :-webkit-backdrop-filter "saturate(180%) blur(20px)"
        :opacity "1")
      '("ul.list > li.current > a span:first-of-type"
        :font-weight "600")
      '("ul.list > li.current::after"
        :background-color "transparent")
      '("ul.list > li:has(+ li.current)::after"
        :background-color "transparent"))
    (:h1 "Outline")
    (if rows
        (:ul :id "outline" :class "list" :data-scroll (scroll-url panel)
          (let ((index 0))
            (dolist (row rows)
              (destructuring-bind (heading text depth) row
                (:li :class (when (zerop index) "current")
                  (:a :href "#"
                      :data-url (outline-jump-url panel heading)
                      :style (format nil "padding-left: ~dpx;"
                                     (outline-indent depth))
                    (:span text)
                    (:span (outline-keywords heading)))))
              (incf index))))
        (:p :class "empty" "This page has no headings."))))

(define-internal-page outline ()
    (:title "Outline")
  "List the headings of the page beside this panel."
  (let ((panel %buffer%))
    (if (outline-panel-p panel)
        (let* ((page (mapped-page panel))
               (rows (when (outline-mappable-p page)
                       (outline-rows page))))
          (setf (heading-ids panel)
                (mapcar (lambda (row)
                          (let ((element (element (first row))))
                            (or (and element (nyxt/dom:get-nyxt-id element))
                                "")))
                        rows)
                (scroll-url panel)
                (unless (member :nyxt-cef *features*)
                  (when rows (outline-scroll-url panel))))
          (outline-html panel rows))
        (spinneret:with-html-string
          (:h1 "Outline")
          (:p :class "empty" "This page has no headings.")))))

(-> outline-read-offsets (buffer list) (or null cons))
(defun outline-read-offsets (page ids)
  "Return PAGE's scroll Y and the document Y of each id in IDS."
  (let ((value (ffi-buffer-evaluate-javascript
                page
                (format nil "(function(){var y=window.scrollY||0,el=document.scrollingElement||document.documentElement,ids=~a,out=[y,window.innerHeight||0,(el&&el.scrollHeight)||0],i,node;for(i=0;i<ids.length;i++){node=document.querySelector('[nyxt-identifier=\"'+ids[i]+'\"]');out.push(node?node.getBoundingClientRect().top+y:null);}return out;})()"
                        (cl-json:encode-json-to-string
                         (coerce ids 'vector))))))
    (when (and (consp value) (realp (first value)))
      value)))

(-> outline-mark-current (outline-panel) t)
(defun outline-mark-current (panel)
  "Mark the heading at the top of PANEL's page."
  (let ((page (mapped-page panel))
        (ids (heading-ids panel)))
    (when (and (outline-mappable-p page) ids (not (closed-p panel)))
      (let ((value (outline-read-offsets page ids)))
        (when (and value (realp (second value)) (realp (third value)))
          (let ((index (outline-current-index (nthcdr 3 value) (first value)
                                              :slop 48
                                              :view-height (second value)
                                              :scroll-height (third value))))
            (when index
              (ffi-buffer-evaluate-javascript-async
               panel
               (format nil "if(window.nyxtOutline)window.nyxtOutline.showCurrent(~d);"
                       index))))))))
  nil)

(-> outline-kick (outline-panel) t)
(defun outline-kick (panel)
  "Ask PANEL to mark the heading at the top of the page.
Updates that arrive while one is in flight collapse into a single follow-up."
  (let (begin)
    (sera:synchronized (panel)
      (setf (pending-p panel) t)
      (unless (updating-p panel)
        (setf (updating-p panel) t
              begin t)))
    (when begin
      (run-thread "outline"
        (outline-refresh-loop panel))))
  nil)

(-> outline-refresh-loop (outline-panel) t)
(defun outline-refresh-loop (panel)
  "Apply collapsed scroll updates until none remain."
  (loop
    (sera:synchronized (panel)
      (unless (and (pending-p panel)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel)))
        (setf (updating-p panel) nil)
        (return))
      (setf (pending-p panel) nil))
    (handler-case (outline-mark-current panel)
      (error (condition)
        (log:debug "Outline refresh failed: ~a" condition))))
  nil)

(-> outline-panel-script () string)
(defun outline-panel-script ()
  "Return the script that scrolls the page when a heading is chosen."
  "(function(){function boot(tries){var list=document.getElementById(\"outline\");if(!list&&tries<120){requestAnimationFrame(function(){boot(tries+1);});return;}if(!list||list.getAttribute(\"data-ready\"))return;list.setAttribute(\"data-ready\",\"1\");list.addEventListener(\"click\",function(event){var node=event.target;if(node&&node.nodeType!==1)node=node.parentElement;var link=node&&node.closest&&node.closest(\"a\");if(!link)return;event.preventDefault();var url=link.getAttribute(\"data-url\");if(url)fetch(url,{mode:\"no-cors\"});});window.nyxtOutline={showCurrent:function(index){var items=list.querySelectorAll(\"li\"),i,current;for(i=0;i<items.length;i++){if(i===index){items[i].classList.add(\"current\");current=items[i];}else items[i].classList.remove(\"current\");}if(current&&current.scrollIntoView)current.scrollIntoView({block:\"nearest\"});}};var refresh=list.getAttribute(\"data-scroll\");if(refresh)fetch(refresh,{mode:\"no-cors\"});}boot(0);})();")

(-> outline-scroll-script (string) string)
(defun outline-scroll-script (url)
  "Return the page script that reports scrolling to URL."
  (concatenate
   'string
   "(function(){if(window.nyxtOutlinePage&&window.nyxtOutlinePage.stop)window.nyxtOutlinePage.stop();var url="
   (cl-json:encode-json-to-string url)
   ";var sending=false,want=false,timer=0,last=-1;function send(){want=true;if(sending)return;sending=true;want=false;fetch(url,{mode:\"no-cors\"}).then(done,done);function done(){sending=false;if(want)send();}}function onScroll(){var bucket=Math.round((window.scrollY||0)/40);if(bucket===last)return;last=bucket;if(timer)clearTimeout(timer);timer=setTimeout(function(){timer=0;send();},150);}window.addEventListener(\"scroll\",onScroll,{capture:true,passive:true});window.nyxtOutlinePage={stop:function(){window.removeEventListener(\"scroll\",onScroll,true);if(timer)clearTimeout(timer);}};})();"))

(export-always 'note-page-scroll)
(-> note-page-scroll (buffer) t)
(defun note-page-scroll (page)
  "Mark the current heading in every open outline that follows PAGE."
  (when (outline-mappable-p page)
    (dolist (window (window-list))
      (dolist (panel (panel-buffers window))
        (when (and (outline-panel-p panel)
                   (eq (mapped-page panel) page)
                   (not (closed-p panel))
                   (not (dead-buffer-p panel)))
          (outline-kick panel)))))
  nil)

(-> outline-install-scroll (outline-panel) t)
(defun outline-install-scroll (panel)
  "Report the mapped page's scroll position to PANEL.
CEF reports scrolling from its own listener. Other renderers install a page script."
  (if (member :nyxt-cef *features*)
      (outline-kick panel)
      (let ((page (mapped-page panel))
            (url (scroll-url panel)))
        (when (and (outline-mappable-p page) url)
          (ffi-buffer-evaluate-javascript-async page (outline-scroll-script url)))))
  nil)

(-> outline-stop-scroll ((maybe buffer)) t)
(defun outline-stop-scroll (page)
  "Remove the scroll reporter from PAGE.
CEF's listener stays; it is not installed per panel."
  (when (and (outline-mappable-p page) (not (member :nyxt-cef *features*)))
    (ffi-buffer-evaluate-javascript-async
     page
     "(function(){if(window.nyxtOutlinePage&&window.nyxtOutlinePage.stop)window.nyxtOutlinePage.stop();})()"))
  nil)

(-> outline-install-ui (outline-panel) t)
(defun outline-install-ui (panel)
  "Start PANEL's script and follow the mapped page's scroll position."
  (unless (or (closed-p panel) (dead-buffer-p panel))
    (ffi-buffer-evaluate-javascript-async panel (outline-panel-script))
    (outline-install-scroll panel))
  nil)

(defmethod on-signal-load-finished :after ((panel outline-panel) url title)
  "Install the outline script once the panel document is in place."
  (declare (ignore title))
  (when (eq 'outline (ignore-errors (internal-page-name url)))
    (outline-install-ui panel)))

(-> outline-reload (outline-panel) t)
(defun outline-reload (panel)
  "Draw PANEL's list again."
  (when (and (not (closed-p panel)) (not (dead-buffer-p panel)))
    (ffi-buffer-load panel (quri:uri (nyxt-url 'outline))))
  nil)

(-> outline-detach-page (outline-panel) t)
(defun outline-detach-page (panel)
  "Stop following PANEL's mapped page."
  (let ((page (mapped-page panel)))
    (when (and page (load-handler panel))
      (hooks:remove-hook (buffer-loaded-hook page) (load-handler panel)))
    (setf (load-handler panel) nil
          (mapped-page panel) nil)
    (outline-stop-scroll page))
  nil)

(-> outline-follow (outline-panel buffer) t)
(defun outline-follow (panel page)
  "Follow PAGE from PANEL."
  (when (outline-mappable-p page)
    (setf (mapped-page panel) page
          (load-handler panel)
          (make-instance 'hooks:handler
                         :name (gensym "OUTLINE-LOAD")
                         :fn (lambda (buffer)
                               (declare (ignore buffer))
                               (unless (or (closed-p panel) (dead-buffer-p panel))
                                 (run-thread "outline"
                                   (outline-reload panel))))))
    (hooks:add-hook (buffer-loaded-hook page) (load-handler panel)))
  nil)

(-> outline-remove-switch (outline-panel) t)
(defun outline-remove-switch (panel)
  "Stop noticing which page PANEL's window shows."
  (when (and (switch-handler panel) (window panel))
    (hooks:remove-hook (window-set-buffer-hook (window panel))
                       (switch-handler panel)))
  (setf (switch-handler panel) nil)
  nil)

(-> outline-ensure-switch (outline-panel) t)
(defun outline-ensure-switch (panel)
  "Follow the page PANEL's window shows."
  (when (and (window panel) (not (switch-handler panel)))
    (setf (switch-handler panel)
          (make-instance 'hooks:handler
                         :name (gensym "OUTLINE-SWITCH")
                         :fn (lambda (window buffer)
                               (declare (ignore window))
                               (when (and (not (closed-p panel))
                                          (outline-mappable-p buffer)
                                          (not (eq buffer (mapped-page panel))))
                                 (outline-detach-page panel)
                                 (outline-follow panel buffer)
                                 (outline-reload panel)))))
    (hooks:add-hook (window-set-buffer-hook (window panel))
                    (switch-handler panel)))
  nil)

(defmethod ffi-buffer-delete :before ((panel outline-panel))
  "Stop following the page before the panel view is destroyed."
  (setf (closed-p panel) t)
  (outline-detach-page panel)
  (outline-remove-switch panel))

(define-command-global add-outline-panel ((window window))
  "Add a panel that lists the headings of the page on the left of WINDOW."
  (let ((panel (or (find-if #'outline-panel-p (panel-buffers window))
                   (add-panel-buffer window
                                     (make-instance 'outline-panel
                                                    :side :left
                                                    :title "Outline")))))
    (setf (closed-p panel) nil)
    (outline-ensure-switch panel)
    (let ((page (and (window panel) (buffer (window panel)))))
      (when (outline-mappable-p page)
        (unless (eq page (mapped-page panel))
          (outline-detach-page panel)
          (outline-follow panel page))))
    (outline-reload panel)
    panel))
