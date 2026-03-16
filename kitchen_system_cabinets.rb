# encoding: UTF-8
require 'sketchup.rb'
require 'json'
module VRZ
module LowerCabinetStepFinal
  PLUGIN_NAME = "kitchen system cabinets"
  DOOR_DICT   = "VRZ_DOOR"
  SNAP_DICT   = "VRZ_SNAP"
  @dialog = nil
  # -----------------------------
  # 배치 툴
  # - 생성된 컴포넌트를 마우스로 배치
  # - 클릭 후 연속 배치 가능
  # - ESC 취소
  # -----------------------------
  class PlacementTool
    SNAP_TOLERANCE = 120.mm
    def initialize(preview_instance, continuous: true)
      @preview_instance = preview_instance
      @definition       = preview_instance.definition
      @continuous       = continuous
      @ip               = Sketchup::InputPoint.new
      @current_tr       = preview_instance.transformation
      bb = @definition.bounds
      @anchor = Geom::Point3d.new(0, 0, bb.min.z)
      @local_body_bounds = VRZ::LowerCabinetStepFinal.read_snap_bounds(@definition)
      if @local_body_bounds.nil?
        @local_body_bounds = {
          min_x: 0.mm, min_y: 0.mm, min_z: bb.min.z,
          max_x: bb.max.x, max_y: bb.max.y, max_z: bb.max.z
        }
      end
    end
    def activate
      Sketchup.set_status_text("기존 가구 근처로 가면 자동 붙이기 / 빈 공간은 자유 배치 / ESC 종료", SB_PROMPT)
    end
    def deactivate(view)
      view.invalidate if view
    end
    def onMouseMove(flags, x, y, view)
      @ip.pick(view, x, y)
      return unless @ip.valid?
      move_preview_to(view)
      view.invalidate
    end
    def draw(view)
      @ip.draw(view) if @ip && @ip.valid?
    end
    def onLButtonDown(flags, x, y, view)
      return unless @preview_instance&.valid?
      model = Sketchup.active_model
      model.start_operation("가구 배치", true)
      begin
        @preview_instance.transformation = @current_tr

        # 배치 확정되는 현재 인스턴스는 독립 정의로 분리
        @preview_instance.make_unique if @preview_instance.respond_to?(:make_unique)

        if @continuous
          # 다음 프리뷰는 원본 definition으로 다시 생성
          @preview_instance = model.active_entities.add_instance(@definition, @current_tr)
          @current_tr = @preview_instance.transformation
        else
          model.select_tool(nil)
        end
        model.commit_operation
      rescue => e
        model.abort_operation
        UI.messagebox("배치 오류: #{e.message}")
      end
    end
    def onCancel(reason, view)
      if @preview_instance&.valid?
        begin
          @preview_instance.erase!
        rescue
        end
      end
      Sketchup.active_model.select_tool(nil)
      view.invalidate if view
    end
    def onKeyDown(key, repeat, flags, view)
      if key == VK_ESCAPE
        onCancel(0, view)
      end
    end
    private
    def move_preview_to(view)
      return unless @preview_instance&.valid?
      pos = @ip.position
      free_target = Geom::Point3d.new(
        pos.x - @anchor.x,
        pos.y - @anchor.y,
        pos.z - @anchor.z
      )
      snap_target = find_auto_attach_target(free_target)
      final_target = snap_target || free_target
      @current_tr = Geom::Transformation.translation(final_target.to_a)
      @preview_instance.transformation = @current_tr
    end
    def find_auto_attach_target(free_target)
      model = Sketchup.active_model
      targets = VRZ::LowerCabinetStepFinal.collect_snap_targets(model, @preview_instance)
      return nil if targets.empty?
      my_free_bounds = world_body_bounds(free_target)
      best_target = nil
      best_score  = nil
      targets.each do |item|
        tb = item[:bounds]
        z_overlap = overlap_length(
          my_free_bounds[:min_z], my_free_bounds[:max_z],
          tb[:min_z], tb[:max_z]
        )
        next if z_overlap <= 0
        x_overlap = overlap_length(
          my_free_bounds[:min_x], my_free_bounds[:max_x],
          tb[:min_x], tb[:max_x]
        )
        # ----------------------------------
        # 좌우 붙이기:
        # 몸통 앞라인(min_y)끼리 강제 정렬
        # ----------------------------------
        side_aligned_y = tb[:min_y] - @local_body_bounds[:min_y]
        y_front_gap    = (my_free_bounds[:min_y] - tb[:min_y]).abs
        # -------------------------
        # 좌측 붙이기 (내 왼쪽면 -> 상대 오른쪽면)
        # -------------------------
        dist_left = (my_free_bounds[:min_x] - tb[:max_x]).abs
        if dist_left <= SNAP_TOLERANCE && y_front_gap <= SNAP_TOLERANCE
          candidate = Geom::Point3d.new(
            tb[:max_x] - @local_body_bounds[:min_x],
            side_aligned_y,
            tb[:min_z] - @local_body_bounds[:min_z]
          )
          score = dist_left + y_front_gap
          if best_score.nil? || score < best_score
            best_score  = score
            best_target = candidate
          end
        end
        # -------------------------
        # 우측 붙이기 (내 오른쪽면 -> 상대 왼쪽면)
        # -------------------------
        dist_right = (my_free_bounds[:max_x] - tb[:min_x]).abs
        if dist_right <= SNAP_TOLERANCE && y_front_gap <= SNAP_TOLERANCE
          candidate = Geom::Point3d.new(
            tb[:min_x] - @local_body_bounds[:max_x],
            side_aligned_y,
            tb[:min_z] - @local_body_bounds[:min_z]
          )
          score = dist_right + y_front_gap
          if best_score.nil? || score < best_score
            best_score  = score
            best_target = candidate
          end
        end
        # ----------------------------------
        # 앞뒤 붙이기:
        # 기존처럼 x는 유동 처리
        # ----------------------------------
        # -------------------------
        # 앞쪽 붙이기 (내 앞면 -> 상대 뒤쪽면)
        # -------------------------
        dist_front = (my_free_bounds[:min_y] - tb[:max_y]).abs
        if dist_front <= SNAP_TOLERANCE && x_overlap > 30.mm
          candidate_x = clamp(
            free_target.x,
            tb[:min_x] - @local_body_bounds[:min_x],
            tb[:max_x] - @local_body_bounds[:max_x]
          )
          candidate = Geom::Point3d.new(
            candidate_x,
            tb[:max_y] - @local_body_bounds[:min_y],
            tb[:min_z] - @local_body_bounds[:min_z]
          )
          score = dist_front
          if best_score.nil? || score < best_score
            best_score  = score
            best_target = candidate
          end
        end
        # -------------------------
        # 뒤쪽 붙이기 (내 뒷면 -> 상대 앞쪽면)
        # -------------------------
        dist_back = (my_free_bounds[:max_y] - tb[:min_y]).abs
        if dist_back <= SNAP_TOLERANCE && x_overlap > 30.mm
          candidate_x = clamp(
            free_target.x,
            tb[:min_x] - @local_body_bounds[:min_x],
            tb[:max_x] - @local_body_bounds[:max_x]
          )
          candidate = Geom::Point3d.new(
            candidate_x,
            tb[:min_y] - @local_body_bounds[:max_y],
            tb[:min_z] - @local_body_bounds[:min_z]
          )
          score = dist_back
          if best_score.nil? || score < best_score
            best_score  = score
            best_target = candidate
          end
        end
      end
      best_target
    end
    def world_body_bounds(target_translation)
      {
        min_x: target_translation.x + @local_body_bounds[:min_x],
        max_x: target_translation.x + @local_body_bounds[:max_x],
        min_y: target_translation.y + @local_body_bounds[:min_y],
        max_y: target_translation.y + @local_body_bounds[:max_y],
        min_z: target_translation.z + @local_body_bounds[:min_z],
        max_z: target_translation.z + @local_body_bounds[:max_z]
      }
    end
    def overlap_length(a_min, a_max, b_min, b_max)
      [0, [a_max, b_max].min - [a_min, b_min].max].max
    end
    def clamp(value, min_value, max_value)
      if min_value > max_value
        center = (min_value + max_value) / 2.0
        return center
      end
      return min_value if value < min_value
      return max_value if value > max_value
      value
    end
  end
  # -----------------------------
  # 기본 유효성 검사
  # -----------------------------
  def self.validate_dimensions(width, depth, kick_height, thickness, door_thickness, body_height)
    if width <= 0
      UI.messagebox("하부장 가로값이 0 이하입니다.")
      return false
    end
    if depth <= 0
      UI.messagebox("하부장 깊이값이 0 이하입니다.")
      return false
    end
    if kick_height < 0
      UI.messagebox("걸레받이 높이는 0 이상이어야 합니다.")
      return false
    end
    if thickness <= 0
      UI.messagebox("몸통 자재 두께가 0 이하입니다.")
      return false
    end
    if door_thickness <= 0
      UI.messagebox("도어 자재 두께가 0 이하입니다.")
      return false
    end
    if body_height <= 0
      UI.messagebox("하부장 몸통 높이가 0 이하입니다. 값을 다시 확인해주세요.")
      return false
    end
    true
  end
  # -----------------------------
  # 목찬넬 타입별 측판 따내기
  # -----------------------------
  def self.mokchanel_notch_size(mokchanel_type)
    case mokchanel_type.to_s
    when "L"
      { depth: 40.mm, height: 60.mm }
    when "I", "U"
      { depth: 18.mm, height: 60.mm }
    else
      { depth: 40.mm, height: 60.mm }
    end
  end
  # -----------------------------
  # 목찬넬 부재 생성
  # 노치(따내기) 위에 딱 맞게 올려주는 실제 목찬넬 부재
  #
  # L타입 ㄴ자 단면:
  #   수평부: 깊이 40mm × 높이 18mm  (y=0~40, z=rail_bottom~+18)
  #   수직부: 깊이 18mm × 높이 42mm  (y=0~18, z=rail_bottom+18~+60)
  #   → 합치면 전체 높이 60mm, 수직부는 수평부 위에 올라탐
  #
  # I타입: 깊이 18mm × 높이 60mm 직사각
  # U타입: 깊이 18mm × 높이 60mm 직사각
  # 길이는 캐비닛 width 전체
  # -----------------------------
  def self.add_mokchanel_rail(parent_entities, mokchanel_type, width, body_z, body_height, thickness)
    notch       = mokchanel_notch_size(mokchanel_type)
    notch_h     = notch[:height]
    notch_d     = notch[:depth]
    rail_bottom = body_z + body_height - notch_h
    t           = mokchanel_type.to_s
    case t
    when "L"
      grp = parent_entities.add_group
      grp.name = "목찬넬(L)"
      ents = grp.entities
      horiz_h = 18.mm
      horiz_d = notch_d
      vert_d  = 18.mm
      vert_h  = notch_h - horiz_h
      vert_z  = rail_bottom + horiz_h
      pts_h = [
        [0,     0,       rail_bottom],
        [width, 0,       rail_bottom],
        [width, horiz_d, rail_bottom],
        [0,     horiz_d, rail_bottom]
      ]
      face_h = ents.add_face(pts_h)
      if face_h
        face_h.reverse! if face_h.normal.z < 0
        face_h.pushpull(horiz_h)
      end
      pts_v = [
        [0,     notch_d - vert_d, vert_z],
        [width, notch_d - vert_d, vert_z],
        [width, notch_d,          vert_z],
        [0,     notch_d,          vert_z]
      ]
      face_v = ents.add_face(pts_v)
      if face_v
        face_v.reverse! if face_v.normal.z < 0
        face_v.pushpull(vert_h)
      end
      grp
    when "I", "U"
      grp = parent_entities.add_group
      grp.name = "목찬넬(" + t + ")"
      ents = grp.entities
      pts = [
        [0,     0,       rail_bottom],
        [width, 0,       rail_bottom],
        [width, notch_d, rail_bottom],
        [0,     notch_d, rail_bottom]
      ]
      face = ents.add_face(pts)
      if face
        face.reverse! if face.normal.z < 0
        face.pushpull(notch_h)
      end
      grp
    end
  end
  # -----------------------------
  # 지정 높이에 목찬넬 부재 생성
  # top_z = 목찬넬 상단 높이
  # -----------------------------
  def self.add_mokchanel_rail_at(parent_entities, mokchanel_type, width, top_z)
    notch       = mokchanel_notch_size(mokchanel_type)
    notch_h     = notch[:height]
    notch_d     = notch[:depth]
    rail_bottom = top_z - notch_h
    t           = mokchanel_type.to_s
    case t
    when "L"
      grp = parent_entities.add_group
      grp.name = "목찬넬(L)"
      ents = grp.entities
      horiz_h = 18.mm
      horiz_d = notch_d
      vert_d  = 18.mm
      vert_h  = notch_h - horiz_h
      vert_z  = rail_bottom + horiz_h
      pts_h = [
        [0,     0,       rail_bottom],
        [width, 0,       rail_bottom],
        [width, horiz_d, rail_bottom],
        [0,     horiz_d, rail_bottom]
      ]
      face_h = ents.add_face(pts_h)
      if face_h
        face_h.reverse! if face_h.normal.z < 0
        face_h.pushpull(horiz_h)
      end
      pts_v = [
        [0,     notch_d - vert_d, vert_z],
        [width, notch_d - vert_d, vert_z],
        [width, notch_d,          vert_z],
        [0,     notch_d,          vert_z]
      ]
      face_v = ents.add_face(pts_v)
      if face_v
        face_v.reverse! if face_v.normal.z < 0
        face_v.pushpull(vert_h)
      end
      grp
    when "I", "U"
      grp = parent_entities.add_group
      grp.name = "목찬넬(" + t + ")"
      ents = grp.entities
      pts = [
        [0,     0,       rail_bottom],
        [width, 0,       rail_bottom],
        [width, notch_d, rail_bottom],
        [0,     notch_d, rail_bottom]
      ]
      face = ents.add_face(pts)
      if face
        face.reverse! if face.normal.z < 0
        face.pushpull(notch_h)
      end
      grp
    end
  end
  # -----------------------------
  # 지정 높이 기준 목찬넬 하부보강대 생성
  # top_z = 목찬넬 상단 높이
  # 보강대 위치 = 목찬넬 하단보다 thickness 만큼 아래
  # -----------------------------
  def self.add_mokchanel_lower_support_at(parent_entities, width, thickness, top_z)
    support_z = top_z - 60.mm - thickness
    add_box(
      parent_entities,
      "목찬넬하부보강대",
      thickness,
      0,
      support_z,
      width - (thickness * 2),
      70.mm,
      thickness
    )
  end
  # -----------------------------
  # 언더레일 기준 서랍 길이
  # 최대 450만 사용
  # -----------------------------
  def self.resolve_undermount_drawer_length(body_depth)
    max_len = body_depth - 50.mm
    return 450.mm if max_len >= 450.mm
    return 400.mm if max_len >= 400.mm
    return 350.mm if max_len >= 350.mm
    return 300.mm if max_len >= 300.mm
    [max_len, 250.mm].max
  end
  # -----------------------------
  # 서랍 박스 자동 계산
  # - 시작점: 마이다 하단에서 30mm 위
  # - 높이: 마이다 총높이 - 100mm
  # - 최소 높이: 69mm
  # -----------------------------
  def self.calc_drawer_box_z(front_z)
    front_z + 30.mm
  end
  def self.calc_drawer_box_height(front_height)
    h = front_height - 100.mm
    h = 69.mm if h < 69.mm
    h
  end
  # -----------------------------
  # 서랍 측판 안쪽 홈 절삭
  # panel_grp : 측판 그룹
  # plane_x   : 홈 시작면 x좌표
  # y_start~y_end / z_start~z_end : 홈 영역
  # groove_depth : 홈 깊이
  # dir_x : 홈 절삭 방향 (-1 또는 1)
  # -----------------------------
  def self.cut_side_groove(panel_grp, plane_x, y_start, y_end, z_start, z_end, groove_depth, dir_x)
    return unless panel_grp&.valid?
    return if groove_depth <= 0
    return if y_end <= y_start
    return if z_end <= z_start
    ents = panel_grp.entities
    pts = [
      [plane_x, y_start, z_start],
      [plane_x, y_end,   z_start],
      [plane_x, y_end,   z_end],
      [plane_x, y_start, z_end]
    ]
    face = ents.add_face(pts)
    return unless face
    desired = Geom::Vector3d.new(dir_x, 0, 0)
    if face.normal.samedirection?(desired)
      face.pushpull(groove_depth)
    else
      face.pushpull(-groove_depth)
    end
  end
  # -----------------------------
  # 서랍 바닥판 홈 절삭 (좌/우 측판 동시)
  # -----------------------------
  def self.cut_drawer_bottom_grooves(left_panel, right_panel, x, box_width, thickness, groove_y_start, groove_y_end, groove_z, bottom_thickness, groove_depth)
    # 좌측판 안쪽면: x + thickness
    cut_side_groove(
      left_panel,
      x + thickness,
      groove_y_start,
      groove_y_end,
      groove_z,
      groove_z + bottom_thickness,
      groove_depth,
      -1
    )
    # 우측판 안쪽면: x + box_width - thickness
    cut_side_groove(
      right_panel,
      x + box_width - thickness,
      groove_y_start,
      groove_y_end,
      groove_z,
      groove_z + bottom_thickness,
      groove_depth,
      1
    )
  end
  # -----------------------------
  # 서랍 박스 생성
  # - 자재 15T 기준
  # - 바닥판 5T
  # - 바닥판 = 홈파서 끼우는 방식
  # - 전면판/뒷판은 측판보다 총 20mm 짧음
  #   => 앞 10mm, 뒤 10mm inset
  # - 측판 안쪽에 실제 홈 절삭 포함
  # -----------------------------
  def self.add_drawer_box(parent_entities, name, x, y, z, box_width, box_depth, side_height, thickness)
    grp = parent_entities.add_group
    grp.name = name
    ents = grp.entities
    bottom_thickness = 5.mm
    # 앞/뒤판은 측판 하단에서 20mm 위에서 시작
    front_back_z      = z + 20.mm
    front_back_height = side_height - 20.mm
    # 바닥판 홈 가공 기준
    groove_depth = 5.mm
    groove_z     = z + 15.mm   # 측판 하단에서 15mm 위에 홈
    groove_inset_front = 5.mm
    groove_inset_back  = 5.mm
    return grp if box_width <= 0 || box_depth <= 0 || side_height <= 0
    return grp if thickness <= 0
    return grp if front_back_height <= 0
    inner_width = box_width - (thickness * 2)
    return grp if inner_width <= 0
    return grp if groove_z + bottom_thickness > z + side_height
    # 측판 깊이
    side_depth = box_depth
    # 바닥판 실제 치수 (홈에 끼워지는 치수)
    bottom_width = inner_width + (groove_depth * 2)
    bottom_depth = box_depth
    return grp if bottom_width <= 0 || bottom_depth <= 0
    # -------------------------
    # 측판
    # -------------------------
    left_panel = add_box(
      ents,
      "#{name}_좌측판",
      x,
      y,
      z,
      thickness,
      side_depth,
      side_height
    )
    right_panel = add_box(
      ents,
      "#{name}_우측판",
      x + box_width - thickness,
      y,
      z,
      thickness,
      side_depth,
      side_height
    )
    # -------------------------
    # 전면판 / 뒷판
    # - 높이가 측판보다 20mm 낮음 (위쪽 기준)
    # - 깊이 방향은 측판 앞/뒷면에 맞춤
    # -------------------------
    front_panel = add_box(
      ents,
      "#{name}_앞판",
      x + thickness,
      y,
      front_back_z,
      inner_width,
      thickness,
      front_back_height
    )
    back_panel = add_box(
      ents,
      "#{name}_뒤판",
      x + thickness,
      y + box_depth - thickness,
      front_back_z,
      inner_width,
      thickness,
      front_back_height
    )
    # -------------------------
    # 측판 안쪽 홈 절삭
    # -------------------------
    groove_y_start = y
    groove_y_end   = y + box_depth
    cut_drawer_bottom_grooves(
      left_panel,
      right_panel,
      x,
      box_width,
      thickness,
      groove_y_start,
      groove_y_end,
      groove_z,
      bottom_thickness,
      groove_depth
    )
    # -------------------------
    # 바닥판 (홈에 끼워짐)
    # -------------------------
    bottom_panel = add_box(
      ents,
      "#{name}_바닥판",
      x + thickness - groove_depth,
      y,
      groove_z,
      bottom_width,
      bottom_depth,
      bottom_thickness
    )
    grp
  end
  # -----------------------------
  # 서랍전면 기준 서랍박스 자동 생성
  # - 색상은 body_groups 쪽으로 넣어서 몸통색 따라감
  # - 최대 450 레일만 사용
  # - 가로폭 = 몸통 내경폭 - 12mm
  # - 좌우 여유 = 6mm / 6mm
  # -----------------------------
  def self.add_drawer_boxes_from_fronts(parent_entities, drawer_front_groups, thickness, body_width, body_depth)
    result = []
    return result if drawer_front_groups.nil? || drawer_front_groups.empty?
    drawer_box_depth = resolve_undermount_drawer_length(body_depth)
    inner_width      = body_width - (thickness * 2)
    return result if inner_width <= 12.mm
    drawer_box_width = inner_width - 12.mm
    drawer_box_x     = thickness + 6.mm
    drawer_front_groups.each_with_index do |front_grp, i|
      next unless front_grp&.valid?
      bounds = front_grp.bounds
      front_z = bounds.min.z
      front_h = bounds.height
      box_z = calc_drawer_box_z(front_z)
      box_h = calc_drawer_box_height(front_h)
      next if drawer_box_width <= (thickness * 2 + 20.mm)
      front_back_y = bounds.max.y
      box_y = front_back_y + 2.mm
      box = add_drawer_box(
        parent_entities,
        "서랍박스#{i + 1}",
        drawer_box_x,
        box_y,
        box_z,
        drawer_box_width,
        drawer_box_depth,
        box_h,
        thickness
      )
      result << box if box
    end
    result
  end
  # -----------------------------
  # 전자레인지장 하부장
  # 서랍 분할 기준 중간 목찬넬 위치 계산
  # -----------------------------
  def self.build_mw_drawer_mokchanel_layout(body_z, body_height, drawer_front_options, mokchanel_type)
    result = {
      extra_notches: [],
      middle_mokchanel_tops: []
    }
    return result if drawer_front_options.nil? || drawer_front_options.length < 2
    gap_values = drawer_front_options.map { |opt| [opt[:height].to_f.mm, 0.mm].max }
    total_gap  = gap_values.inject(0.mm) { |sum, v| sum + v }
    usable_h   = body_height - total_gap
    return result if usable_h <= 0
    drawer_count_calc = drawer_front_options.length
    one_h             = usable_h / drawer_count_calc.to_f
    top_of_body       = body_z + body_height
    notch_info = mokchanel_notch_size(mokchanel_type)
    notch_d    = notch_info[:depth]
    notch_h    = notch_info[:height]
    cumulative_gap = 0.mm
    (0...(drawer_count_calc - 1)).each do |i|
      cumulative_gap += gap_values[i]
      boundary_z = top_of_body - cumulative_gap - (one_h * (i + 1))
      result[:extra_notches] << {
        top:    boundary_z,
        bottom: boundary_z - notch_h,
        depth:  notch_d
      }
      result[:middle_mokchanel_tops] << boundary_z
    end
    result
  end
  # -----------------------------
  # 전자레인지장 하부장 전용
  # 서랍 옵션 기본값 보정
  # -----------------------------
  def self.normalize_mw_drawer_front_options(drawer_count, drawer_front_options)
    options = drawer_front_options || []
    if options.empty?
      options = Array.new([drawer_count.to_i, 1].max) do
        { width: 4.mm, height: 25.mm, state: "closed" }
      end
    end
    options
  end
  # -----------------------------
  # 전자레인지장 하부장 전용
  # 하부장 전체 생성
  # -----------------------------
  def self.build_mw_lower_cabinet(cabinet_ents, params)
    width                = params[:width]
    depth                = params[:depth]
    body_z               = params[:body_z]
    body_height          = params[:body_height]
    thickness            = params[:thickness]
    door_thickness       = params[:door_thickness]
    mokchanel_type       = params[:mokchanel_type]
    drawer_count         = params[:drawer_count]
    drawer_front_options = params[:drawer_front_options]
    inner_width = width - (thickness * 2)
    body_groups      = []
    mokchanel_groups = []
    door_groups      = []
    drawer_front_options = normalize_mw_drawer_front_options(drawer_count, drawer_front_options)
    layout_info = build_mw_drawer_mokchanel_layout(
      body_z,
      body_height,
      drawer_front_options,
      mokchanel_type
    )
    # 측판 (중간 목찬넬 자리까지 따내기)
    left_side = add_left_side_panel(
      cabinet_ents,
      body_z,
      depth,
      body_height,
      thickness,
      mokchanel_type,
      layout_info[:extra_notches]
    )
    body_groups << left_side
    right_side = add_right_side_panel(
      cabinet_ents,
      width,
      body_z,
      depth,
      body_height,
      thickness,
      mokchanel_type,
      layout_info[:extra_notches]
    )
    body_groups << right_side
    lower_back_thickness = 5.mm
    lower_bottom_y       = 30.mm
    lower_back_y         = depth - thickness - lower_back_thickness
    lower_bottom_depth   = lower_back_y - lower_bottom_y
    bottom_panel = add_box(
      cabinet_ents,
      "하부판",
      thickness,
      lower_bottom_y,
      body_z,
      inner_width,
      lower_bottom_depth,
      thickness
    )
    body_groups << bottom_panel
    back_panel = add_box(
      cabinet_ents,
      "하부뒷판",
      thickness,
      lower_back_y,
      body_z,
      inner_width,
      lower_back_thickness,
      body_height
    )
    body_groups << back_panel
    # 뒤상부보강대
    rear_rail_y = lower_back_y - 70.mm
    rear_rail_z = body_z + body_height - thickness
    rear_rail = add_box(
      cabinet_ents,
      "뒤상부보강대",
      thickness,
      rear_rail_y,
      rear_rail_z,
      inner_width,
      70.mm,
      thickness
    )
    body_groups << rear_rail
    # 최상단 하부보강대
    front_support_z = body_z + body_height - 60.mm - thickness
    top_support = add_box(
      cabinet_ents,
      "목찬넬하부보강대",
      thickness,
      0,
      front_support_z,
      inner_width,
      70.mm,
      thickness
    )
    body_groups << top_support
    # 서랍전면
    door_groups = add_drawer_fronts(
      cabinet_ents,
      width,
      body_z,
      body_height,
      door_thickness,
      drawer_front_options,
      thickness,
      mokchanel_type
    )
    # 서랍박스 자동 생성
    drawer_box_groups = add_drawer_boxes_from_fronts(
      cabinet_ents,
      door_groups,
      thickness,
      width,
      depth
    )
    body_groups.concat(drawer_box_groups)
    # 최상단 목찬넬
    top_mokchanel = add_mokchanel_rail(
      cabinet_ents,
      mokchanel_type,
      width,
      body_z,
      body_height,
      thickness
    )
    mokchanel_groups << top_mokchanel if top_mokchanel
    # 중간 목찬넬 + 중간 하부보강대 반복
    layout_info[:middle_mokchanel_tops].each_with_index do |top_z, idx|
      mid_mok = add_mokchanel_rail_at(cabinet_ents, mokchanel_type, width, top_z)
      if mid_mok
        mid_mok.name = "목찬넬중간#{idx + 1}"
        mokchanel_groups << mid_mok
      end
      mid_support = add_mokchanel_lower_support_at(cabinet_ents, width, thickness, top_z)
      if mid_support
        mid_support.name = "목찬넬중간하부보강대#{idx + 1}"
        body_groups << mid_support
      end
    end
    {
      body_groups: body_groups,
      mokchanel_groups: mokchanel_groups,
      door_groups: door_groups
    }
  end
  # -----------------------------
  # 색상 / 텍스처 재질 관련
  # -----------------------------
  def self.hex_to_rgb(hex)
    hex = hex.to_s.strip.sub('#', '')
    return [245, 245, 245] unless hex.match?(/\A[\h]{6}\z/)
    r = hex[0..1].to_i(16)
    g = hex[2..3].to_i(16)
    b = hex[4..5].to_i(16)
    [r, g, b]
  end
  def self.ensure_color_material(material_name, hex_color)
    model = Sketchup.active_model
    mats  = model.materials
    mat   = mats[material_name] || mats.add(material_name)
    r, g, b = hex_to_rgb(hex_color)
    mat.color = Sketchup::Color.new(r, g, b)
    mat
  end
  def self.ensure_texture_material(material_name, texture_path)
    path = texture_path.to_s.strip
    return nil if path.empty?
    if path.start_with?("file:///")
      path = path.sub("file:///", "")
      path = path.gsub("/", "\\") if Sketchup.platform == :platform_win
    end
    return nil unless File.exist?(path)
    model = Sketchup.active_model
    mats  = model.materials
    mat   = mats[material_name] || mats.add(material_name)
    begin
      mat.texture = path
      mat
    rescue => e
      UI.messagebox("텍스처 적용 오류: #{e.message}")
      nil
    end
  end
  def self.apply_material_recursive(entity, material)
    return unless entity&.valid?
    return unless material
    entity.material = material if entity.respond_to?(:material=)
    if entity.respond_to?(:entities)
      entity.entities.each do |child|
        if child.is_a?(Sketchup::Face)
          child.material = material
          child.back_material = material
        elsif child.is_a?(Sketchup::Group) || child.is_a?(Sketchup::ComponentInstance)
          apply_material_recursive(child, material)
        end
      end
    end
  end
  # -----------------------------
  # 스냅 bounds 저장 / 읽기
  # 몸통 기준 외곽만 저장해서
  # 도어/마이다/앞쪽 2mm 오프셋은 무시하고 붙이기 위함
  # -----------------------------
  def self.write_snap_bounds(entity, min_x, min_y, min_z, max_x, max_y, max_z)
    return unless entity
    entity.set_attribute(SNAP_DICT, "min_x", min_x.to_f)
    entity.set_attribute(SNAP_DICT, "min_y", min_y.to_f)
    entity.set_attribute(SNAP_DICT, "min_z", min_z.to_f)
    entity.set_attribute(SNAP_DICT, "max_x", max_x.to_f)
    entity.set_attribute(SNAP_DICT, "max_y", max_y.to_f)
    entity.set_attribute(SNAP_DICT, "max_z", max_z.to_f)
  end
  def self.read_snap_bounds(entity)
    return nil unless entity
    targets = [entity]
    if entity.respond_to?(:definition) && entity.definition
      targets << entity.definition
    end
    targets.each do |target|
      min_x = target.get_attribute(SNAP_DICT, "min_x")
      min_y = target.get_attribute(SNAP_DICT, "min_y")
      min_z = target.get_attribute(SNAP_DICT, "min_z")
      max_x = target.get_attribute(SNAP_DICT, "max_x")
      max_y = target.get_attribute(SNAP_DICT, "max_y")
      max_z = target.get_attribute(SNAP_DICT, "max_z")
      next if [min_x, min_y, min_z, max_x, max_y, max_z].any?(&:nil?)
      return {
        min_x: min_x.to_f,
        min_y: min_y.to_f,
        min_z: min_z.to_f,
        max_x: max_x.to_f,
        max_y: max_y.to_f,
        max_z: max_z.to_f
      }
    end
    nil
  end
  # -----------------------------
  # 배치 중 자동붙이기 대상 수집
  # 현재 프리뷰 자신은 제외
  # -----------------------------
  def self.collect_snap_targets(model, preview_instance = nil)
    result = []
    model.active_entities.each do |ent|
      next unless ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)
      next if preview_instance && ent == preview_instance
      next unless ent.valid?
      local_bounds = read_snap_bounds(ent)
      next unless local_bounds
      tr = ent.transformation
      pts = [
        Geom::Point3d.new(local_bounds[:min_x], local_bounds[:min_y], local_bounds[:min_z]),
        Geom::Point3d.new(local_bounds[:max_x], local_bounds[:min_y], local_bounds[:min_z]),
        Geom::Point3d.new(local_bounds[:min_x], local_bounds[:max_y], local_bounds[:min_z]),
        Geom::Point3d.new(local_bounds[:max_x], local_bounds[:max_y], local_bounds[:min_z]),
        Geom::Point3d.new(local_bounds[:min_x], local_bounds[:min_y], local_bounds[:max_z]),
        Geom::Point3d.new(local_bounds[:max_x], local_bounds[:min_y], local_bounds[:max_z]),
        Geom::Point3d.new(local_bounds[:min_x], local_bounds[:max_y], local_bounds[:max_z]),
        Geom::Point3d.new(local_bounds[:max_x], local_bounds[:max_y], local_bounds[:max_z])
      ].map { |pt| pt.transform(tr) }
      xs = pts.map(&:x)
      ys = pts.map(&:y)
      zs = pts.map(&:z)
      result << {
        entity: ent,
        bounds: {
          min_x: xs.min, max_x: xs.max,
          min_y: ys.min, max_y: ys.max,
          min_z: zs.min, max_z: zs.max
        }
      }
    end
    result
  end
  # -----------------------------
  # 배치 툴 시작
  # -----------------------------
  def self.start_placement_tool(component_instance, continuous = true)
    return unless component_instance&.valid?
    Sketchup.active_model.select_tool(
      PlacementTool.new(component_instance, continuous: continuous)
    )
  end
  # -----------------------------
  # 기본 박스 생성
  # -----------------------------
  def self.add_box(parent_entities, name, x, y, z, sx, sy, sz)
    grp = parent_entities.add_group
    grp.name = name
    ents = grp.entities
    pts = [
      [x, y, z],
      [x + sx, y, z],
      [x + sx, y + sy, z],
      [x, y + sy, z]
    ]
    face = ents.add_face(pts)
    return grp unless face
    face.reverse! if face.normal.z < 0
    face.pushpull(sz)
    grp
  end
  # -----------------------------
  # 측판
  # extra_notches:
  # [{ top: z값, bottom: z값, depth: y깊이 }, ...]
  # -----------------------------
  def self.add_left_side_panel(parent_entities, base_z, depth, height, thickness, mokchanel_type, extra_notches = [])
    notch = mokchanel_notch_size(mokchanel_type)
    default_top    = base_z + height
    default_bottom = base_z + height - notch[:height]
    default_depth  = notch[:depth]
    all_notches = [
      { top: default_top, bottom: default_bottom, depth: default_depth }
    ]
    Array(extra_notches).each do |n|
      top    = n[:top].to_f
      bottom = n[:bottom].to_f
      d      = n[:depth].to_f
      next if top <= bottom
      next if d <= 0
      all_notches << { top: top, bottom: bottom, depth: d }
    end
    all_notches = all_notches.sort_by { |n| -n[:top] }
    grp = parent_entities.add_group
    grp.name = "좌측판"
    ents = grp.entities
    pts = []
    pts << [0, 0, base_z]
    pts << [0, depth, base_z]
    pts << [0, depth, base_z + height]
    all_notches.each_with_index do |n, idx|
      pts << [0, n[:depth], n[:top]]
      pts << [0, n[:depth], n[:bottom]]
      pts << [0, 0, n[:bottom]]
      if idx < all_notches.length - 1
        next_top = all_notches[idx + 1][:top]
        pts << [0, 0, next_top]
      end
    end
    face = ents.add_face(pts)
    return grp unless face
    face.reverse! if face.normal.x < 0
    face.pushpull(thickness)
    grp
  end
  def self.add_right_side_panel(parent_entities, width, base_z, depth, height, thickness, mokchanel_type, extra_notches = [])
    notch = mokchanel_notch_size(mokchanel_type)
    default_top    = base_z + height
    default_bottom = base_z + height - notch[:height]
    default_depth  = notch[:depth]
    all_notches = [
      { top: default_top, bottom: default_bottom, depth: default_depth }
    ]
    Array(extra_notches).each do |n|
      top    = n[:top].to_f
      bottom = n[:bottom].to_f
      d      = n[:depth].to_f
      next if top <= bottom
      next if d <= 0
      all_notches << { top: top, bottom: bottom, depth: d }
    end
    all_notches = all_notches.sort_by { |n| -n[:top] }
    grp = parent_entities.add_group
    grp.name = "우측판"
    ents = grp.entities
    pts = []
    pts << [width, 0, base_z]
    pts << [width, depth, base_z]
    pts << [width, depth, base_z + height]
    all_notches.each_with_index do |n, idx|
      pts << [width, n[:depth], n[:top]]
      pts << [width, n[:depth], n[:bottom]]
      pts << [width, 0, n[:bottom]]
      if idx < all_notches.length - 1
        next_top = all_notches[idx + 1][:top]
        pts << [width, 0, next_top]
      end
    end
    face = ents.add_face(pts)
    return grp unless face
    face.reverse! if face.normal.x > 0
    face.pushpull(thickness)
    grp
  end
  # -----------------------------
  # 도어 패널
  # -----------------------------
  def self.add_door_panel(parent_entities, name, x, y, z, width, door_thickness, height, mokchanel_type)
    grp = parent_entities.add_group
    grp.name = name
    ents = grp.entities
    if mokchanel_type.to_s == "I"
      front_flat = 3.mm
      chamfer_h  = 15.mm
      chamfer_d  = 15.mm
      front_flat = [front_flat, door_thickness].min
      chamfer_d  = [chamfer_d, door_thickness - front_flat].min
      chamfer_h  = [chamfer_h, height].min
      pts = [
        [x, y, z],
        [x, y + door_thickness, z],
        [x, y + door_thickness, z + height - chamfer_h],
        [x, y + front_flat, z + height],
        [x, y, z + height]
      ]
    else
      pts = [
        [x, y, z],
        [x, y + door_thickness, z],
        [x, y + door_thickness, z + height],
        [x, y, z + height]
      ]
    end
    face = ents.add_face(pts)
    return grp unless face
    face.reverse! if face.normal.x < 0
    face.pushpull(width)
    grp
  end
  # -----------------------------
  # 서랍 전면 패널 (I타입 각치기 포함)
  # add_door_panel 과 동일한 챔퍼 로직 적용
  # -----------------------------
  def self.add_drawer_front_panel(parent_entities, name, x, y, z, width, door_thickness, height, mokchanel_type)
    grp = parent_entities.add_group
    grp.name = name
    ents = grp.entities
    if mokchanel_type.to_s == "I"
      front_flat = 3.mm
      chamfer_h  = 15.mm
      chamfer_d  = 15.mm
      front_flat = [front_flat, door_thickness].min
      chamfer_d  = [chamfer_d, door_thickness - front_flat].min
      chamfer_h  = [chamfer_h, height].min
      pts = [
        [x, y, z],
        [x, y + door_thickness, z],
        [x, y + door_thickness, z + height - chamfer_h],
        [x, y + front_flat, z + height],
        [x, y, z + height]
      ]
    else
      pts = [
        [x, y, z],
        [x, y + door_thickness, z],
        [x, y + door_thickness, z + height],
        [x, y, z + height]
      ]
    end
    face = ents.add_face(pts)
    return grp unless face
    face.reverse! if face.normal.x < 0
    face.pushpull(width)
    grp
  end
  # -----------------------------
  # 도어 속성 저장
  # -----------------------------
  def self.store_door_attributes(door_group, index, hinge, actual_x, door_y, door_z, actual_door_width, actual_door_height, door_thickness)
    door_group.set_attribute(DOOR_DICT, "index", index)
    door_group.set_attribute(DOOR_DICT, "hinge", hinge.to_s)
    door_group.set_attribute(DOOR_DICT, "state", "closed")
    door_group.set_attribute(DOOR_DICT, "open_angle", 75.0)
    door_group.set_attribute(DOOR_DICT, "x", actual_x.to_f)
    door_group.set_attribute(DOOR_DICT, "y", door_y.to_f)
    door_group.set_attribute(DOOR_DICT, "z", door_z.to_f)
    door_group.set_attribute(DOOR_DICT, "width", actual_door_width.to_f)
    door_group.set_attribute(DOOR_DICT, "height", actual_door_height.to_f)
    door_group.set_attribute(DOOR_DICT, "door_thickness", door_thickness.to_f)
    door_group.set_attribute(DOOR_DICT, "closed_xform", door_group.transformation.to_a)
  end
  def self.add_doors(parent_entities, width, body_z, body_height, door_thickness, door_count, door_options, mokchanel_type)
    return [] if door_count <= 0
    created_doors   = []
    front_offset    = 2.mm
    base_door_width = width / door_count.to_f
    door_y          = -(door_thickness + front_offset)
    door_z          = body_z
    door_count.times do |i|
      option = door_options[i] || { height: 25.mm, width: 4.mm, hinge: "left", open: false }
      reduce_h = [option[:height].to_f, 0].max
      reduce_w = [option[:width].to_f, 0].max
      hinge    = option[:hinge].to_s
      open_now = !!option[:open]
      actual_door_height = body_height - reduce_h
      actual_door_width  = base_door_width - reduce_w
      next if actual_door_height <= 0
      next if actual_door_width <= 0
      base_x   = i * base_door_width
      actual_x = base_x + (reduce_w / 2.0)
      door_group = add_door_panel(
        parent_entities,
        "도어#{i + 1}",
        actual_x,
        door_y,
        door_z,
        actual_door_width,
        door_thickness,
        actual_door_height,
        mokchanel_type
      )
      store_door_attributes(
        door_group,
        i + 1,
        hinge,
        actual_x,
        door_y,
        door_z,
        actual_door_width,
        actual_door_height,
        door_thickness
      )
      open_door_entity(door_group) if open_now
      created_doors << door_group
    end
    created_doors
  end
  # -----------------------------
  # 도어 찾기
  # -----------------------------
  def self.collect_door_groups(entities, result = [])
    entities.each do |ent|
      next unless ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)
      result << ent if ent.get_attribute(DOOR_DICT, "index")
      if ent.is_a?(Sketchup::ComponentInstance)
        collect_door_groups(ent.definition.entities, result)
      elsif ent.is_a?(Sketchup::Group)
        collect_door_groups(ent.entities, result)
      end
    end
    result
  end
  def self.door_groups_in_model(model = Sketchup.active_model)
    collect_door_groups(model.entities, [])
  end
  # -----------------------------
  # 도어 열기 / 닫기
  # -----------------------------
  def self.door_hinge_point(door_group)
    x     = door_group.get_attribute(DOOR_DICT, "x").to_f
    y     = door_group.get_attribute(DOOR_DICT, "y").to_f
    z     = door_group.get_attribute(DOOR_DICT, "z").to_f
    w     = door_group.get_attribute(DOOR_DICT, "width").to_f
    t     = door_group.get_attribute(DOOR_DICT, "door_thickness").to_f
    hinge = door_group.get_attribute(DOOR_DICT, "hinge").to_s
    hinge_y = y + t
    if hinge == "right"
      Geom::Point3d.new(x + w, hinge_y, z)
    else
      Geom::Point3d.new(x, hinge_y, z)
    end
  end
  def self.open_door_entity(door_group)
    return unless door_group&.valid?
    return if door_group.get_attribute(DOOR_DICT, "state") == "open"
    hinge = door_group.get_attribute(DOOR_DICT, "hinge").to_s
    angle = door_group.get_attribute(DOOR_DICT, "open_angle", 75.0).to_f.degrees
    angle = -angle if hinge == "left"
    hinge_point = door_hinge_point(door_group)
    hinge_axis  = Geom::Vector3d.new(0, 0, 1)
    rotation    = Geom::Transformation.rotation(hinge_point, hinge_axis, angle)
    door_group.transform!(rotation)
    door_group.set_attribute(DOOR_DICT, "state", "open")
  end
  def self.close_door_entity(door_group)
    return unless door_group&.valid?
    return if door_group.get_attribute(DOOR_DICT, "state") == "closed"
    xform_arr = door_group.get_attribute(DOOR_DICT, "closed_xform")
    return unless xform_arr.is_a?(Array) && xform_arr.length == 16
    closed_xform  = Geom::Transformation.new(xform_arr)
    current_xform = door_group.transformation
    reset_xform   = closed_xform * current_xform.inverse
    door_group.transform!(reset_xform)
    door_group.set_attribute(DOOR_DICT, "state", "closed")
  end
  def self.open_all_doors
    model = Sketchup.active_model
    doors = door_groups_in_model(model)
    if doors.empty?
      UI.messagebox("열 수 있는 도어가 없습니다.")
      return
    end
    model.start_operation("전체 도어 열기", true)
    begin
      doors.each { |door| open_door_entity(door) }
      model.commit_operation
    rescue => e
      model.abort_operation
      UI.messagebox("도어 열기 오류: #{e.message}")
    end
  end
  def self.close_all_doors
    model = Sketchup.active_model
    doors = door_groups_in_model(model)
    if doors.empty?
      UI.messagebox("닫을 수 있는 도어가 없습니다.")
      return
    end
    model.start_operation("전체 도어 닫기", true)
    begin
      doors.each { |door| close_door_entity(door) }
      model.commit_operation
    rescue => e
      model.abort_operation
      UI.messagebox("도어 닫기 오류: #{e.message}")
    end
  end
  # -----------------------------
  # 재질 적용
  # -----------------------------
  def self.resolve_material(mode, color, texture, mat_name_prefix)
    if mode == "color"
      ensure_color_material("#{mat_name_prefix}_#{color.gsub('#', '')}", color)
    else
      ensure_texture_material("#{mat_name_prefix}_TEX", texture)
    end
  end
  def self.pick_material_row(material_rows, preferred_key, fallback_key = nil)
    row = material_rows[preferred_key]
    row = material_rows[fallback_key] if (!row || row.empty?) && fallback_key
    row || {}
  end
  def self.apply_cabinet_materials(group_sets, material_rows, cabinet_type = :lower)
    material_rows ||= {}
    group_sets     ||= {}
    case cabinet_type
    when :upper_open
      body_row   = pick_material_row(material_rows, "mat_upper_open", "mat_upper_body")
      door_row   = pick_material_row(material_rows, "mat_upper_door")
      epf_row    = pick_material_row(material_rows, "mat_upper_epf")
      body_material   = resolve_material(body_row["mode"].to_s, body_row["color"].to_s, body_row["texture"].to_s, "VRZ_UPPER_OPEN_BODY")
      door_material   = resolve_material(door_row["mode"].to_s, door_row["color"].to_s, door_row["texture"].to_s, "VRZ_UPPER_DOOR")
      ep_material     = resolve_material(epf_row["mode"].to_s, epf_row["color"].to_s, epf_row["texture"].to_s, "VRZ_UPPER_EPF")
      filler_material = ep_material
    when :upper
      body_row   = pick_material_row(material_rows, "mat_upper_body")
      door_row   = pick_material_row(material_rows, "mat_upper_door")
      epf_row    = pick_material_row(material_rows, "mat_upper_epf")
      body_material   = resolve_material(body_row["mode"].to_s, body_row["color"].to_s, body_row["texture"].to_s, "VRZ_UPPER_BODY")
      door_material   = resolve_material(door_row["mode"].to_s, door_row["color"].to_s, door_row["texture"].to_s, "VRZ_UPPER_DOOR")
      ep_material     = resolve_material(epf_row["mode"].to_s, epf_row["color"].to_s, epf_row["texture"].to_s, "VRZ_UPPER_EPF")
      filler_material = ep_material
    when :lower_open
      body_row   = pick_material_row(material_rows, "mat_lower_open", "mat_lower_body")
      door_row   = pick_material_row(material_rows, "mat_lower_door")
      epf_row    = pick_material_row(material_rows, "mat_lower_epf")
      body_material   = resolve_material(body_row["mode"].to_s, body_row["color"].to_s, body_row["texture"].to_s, "VRZ_LOWER_OPEN_BODY")
      door_material   = resolve_material(door_row["mode"].to_s, door_row["color"].to_s, door_row["texture"].to_s, "VRZ_LOWER_DOOR")
      ep_material     = resolve_material(epf_row["mode"].to_s, epf_row["color"].to_s, epf_row["texture"].to_s, "VRZ_LOWER_EPF")
      filler_material = ep_material
    else
      body_row   = pick_material_row(material_rows, "mat_lower_body")
      door_row   = pick_material_row(material_rows, "mat_lower_door")
      epf_row    = pick_material_row(material_rows, "mat_lower_epf")
      body_material   = resolve_material(body_row["mode"].to_s, body_row["color"].to_s, body_row["texture"].to_s, "VRZ_LOWER_BODY")
      door_material   = resolve_material(door_row["mode"].to_s, door_row["color"].to_s, door_row["texture"].to_s, "VRZ_LOWER_DOOR")
      ep_material     = resolve_material(epf_row["mode"].to_s, epf_row["color"].to_s, epf_row["texture"].to_s, "VRZ_LOWER_EPF")
      filler_material = ep_material
    end
    Array(group_sets[:body]).each   { |grp| apply_material_recursive(grp, body_material) }   if body_material
    Array(group_sets[:door]).each   { |grp| apply_material_recursive(grp, door_material) }   if door_material
    Array(group_sets[:ep]).each     { |grp| apply_material_recursive(grp, ep_material) }     if ep_material
    Array(group_sets[:filler]).each { |grp| apply_material_recursive(grp, filler_material) } if filler_material
  end
  # -----------------------------
  # EP / FILLER 생성
  # -----------------------------
  def self.add_filler(parent_entities, name, x, y, z, front_width, depth_length, height)
    add_box(parent_entities, name, x, y, z, front_width, depth_length, height)
  end
  def self.add_ep_panel(parent_entities, name, x, y, z, thickness, depth, height)
    add_box(parent_entities, name, x, y, z, thickness, depth, height)
  end
  # -----------------------------
  # 선반 생성 (하부수납장 전용)
  # -----------------------------
  def self.add_shelves(parent_entities, thickness, body_z, front_support_z, shelf_count, shelf_width, shelf_depth, body_groups)
    return if shelf_count.to_i <= 0
    return if shelf_width <= 0
    return if shelf_depth <= 0
    shelf_front_inset = 60.mm
    clear_bottom = body_z + thickness
    clear_top    = front_support_z
    usable_h     = clear_top - clear_bottom - (shelf_count * thickness)
    return if usable_h < 0
    gap = usable_h / (shelf_count + 1).to_f
    shelf_count.times do |i|
      shelf_z = clear_bottom + gap * (i + 1) + thickness * i
      shelf = add_box(
        parent_entities,
        "선반#{i + 1}",
        thickness, shelf_front_inset, shelf_z,
        shelf_width, shelf_depth, thickness
      )
      body_groups << shelf
    end
  end
  # -----------------------------
  # 공통 데이터 파싱
  # -----------------------------
  def self.parse_common_data(data)
    counter_height = data["counter_height"].to_f.mm
    top_thickness  = data["top_thickness"].to_f.mm
    kick_height    = data["kick_height"].to_f.mm
    thickness      = data["thickness"].to_f.mm
    door_thickness = data["door_thickness"].to_f.mm
    body_height    = data["body_height"].to_f.mm
    width          = data["width"].to_f.mm
    depth          = data["depth"].to_f.mm
    door_count     = data["door_count"].to_i
    mokchanel_type = data["mokchanel_type"].to_s
    door_options = (data["door_options"] || []).map do |item|
      {
        height: item["height"].to_f.mm,
        width:  item["width"].to_f.mm,
        hinge:  item["hinge"].to_s,
        open:   !!item["open"]
      }
    end
    material_rows = data["material_rows"] || {}
    filler_use    = data["filler_use"].to_s
    filler_width  = data["filler_width"].to_f.mm
    filler_depth  = data["filler_depth"].to_f.mm
    filler_height = data["filler_height"].to_f.mm
    ep_use    = data["ep_use"].to_s
    ep_width  = data["ep_width"].to_f.mm
    ep_height = data["ep_height"].to_f.mm
    {
      counter_height: counter_height,
      top_thickness:  top_thickness,
      kick_height:    kick_height,
      thickness:      thickness,
      door_thickness: door_thickness,
      body_height:    body_height,
      width:          width,
      depth:          depth,
      door_count:     door_count,
      mokchanel_type: mokchanel_type,
      door_options:   door_options,
      material_rows:  material_rows,
      filler_use:     filler_use,
      filler_width:   filler_width,
      filler_depth:   filler_depth,
      filler_height:  filler_height,
      ep_use:         ep_use,
      ep_width:       ep_width,
      ep_height:      ep_height
    }
  end
  # -----------------------------
  # 서랍 전면 상태 적용
  # closed_xform 을 기준으로 열기/닫기 처리
  # 도어와 동일한 구조로, 재호출 시 누적 이동 방지
  # -----------------------------
  def self.apply_drawer_front_state(drawer_group, state)
    return unless drawer_group&.valid?
    state_str = state.to_s.downcase
    # closed_xform 이 아직 저장되지 않았으면 현재 transform 을 저장
    unless drawer_group.get_attribute(DOOR_DICT, "closed_xform")
      drawer_group.set_attribute(DOOR_DICT, "closed_xform", drawer_group.transformation.to_a)
    end
    return if state_str == "closed"
    move_y = -80.mm
    tr = Geom::Transformation.translation([0, move_y, 0])
    drawer_group.transform!(tr)
    drawer_group.set_attribute(DOOR_DICT, "state", "open")
  end
  # -----------------------------
  # 서랍 전면 닫기 (도어와 동일한 closed_xform 복원 방식)
  # -----------------------------
  def self.close_drawer_front_entity(drawer_group)
    return unless drawer_group&.valid?
    return if drawer_group.get_attribute(DOOR_DICT, "state") == "closed"
    xform_arr = drawer_group.get_attribute(DOOR_DICT, "closed_xform")
    return unless xform_arr.is_a?(Array) && xform_arr.length == 16
    closed_xform  = Geom::Transformation.new(xform_arr)
    current_xform = drawer_group.transformation
    reset_xform   = closed_xform * current_xform.inverse
    drawer_group.transform!(reset_xform)
    drawer_group.set_attribute(DOOR_DICT, "state", "closed")
  end
  # -----------------------------
  # 서랍 전면 생성
  # 가로폭은 몸통 전체폭(width) 기준 외부 마이다 방식
  #   - actual_w = width - reduce_w
  #   - x 시작위치 = reduce_w / 2
  # -----------------------------
  def self.add_drawer_fronts(parent_entities, width, body_z, body_height, door_thickness, drawer_options, thickness, mokchanel_type)
    drawer_count = drawer_options.to_a.length
    return [] if drawer_count <= 0
    created = []
    front_offset = 2.mm
    drawer_y = -(door_thickness + front_offset)
    gap_values    = drawer_options.map { |opt| [opt[:height].to_f, 0].max }
    width_reduces = drawer_options.map { |opt| [opt[:width].to_f, 0].max }
    total_gap = gap_values.inject(0.mm) { |sum, v| sum + v }
    usable_h  = body_height - total_gap
    return [] if usable_h <= 0
    one_h       = usable_h / drawer_count.to_f
    top_of_body = body_z + body_height
    drawer_options.each_with_index do |opt, i|
      reduce_w = width_reduces[i]
      state    = opt[:state].to_s.downcase
      # 마이다(외부 서랍전면)는 몸통 전체폭 기준
      actual_w = width - reduce_w
      actual_h = one_h
      next if actual_w <= 0
      next if actual_h <= 0
      gap_before = gap_values[0..i].inject(0.mm) { |sum, v| sum + v }
      z = top_of_body - gap_before - (one_h * (i + 1))
      # 줄인 폭을 좌우 반씩 배분
      x = reduce_w / 2.0
      grp = add_drawer_front_panel(
        parent_entities,
        "서랍전면" + (i + 1).to_s,
        x, drawer_y, z,
        actual_w,
        door_thickness,
        actual_h,
        mokchanel_type
      )
      grp.set_attribute(DOOR_DICT, "drawer_front", true)
      grp.set_attribute(DOOR_DICT, "state", state)
      apply_drawer_front_state(grp, state)
      created << grp
    end
    created
  end
  # -----------------------------
  # 싱크대장 생성
  # -----------------------------
  def self.create_sink_cabinet(params)
    width          = params[:width]
    depth          = params[:depth]
    kick_height    = params[:kick_height]
    thickness      = params[:thickness]
    door_thickness = params[:door_thickness]
    body_height    = params[:body_height]
    door_count     = params[:door_count]
    door_options   = params[:door_options]
    mokchanel_type = params[:mokchanel_type]
    material_rows  = params[:material_rows]
    filler_use     = params[:filler_use]
    filler_width   = params[:filler_width]
    filler_depth   = params[:filler_depth]
    filler_height  = params[:filler_height]
    ep_use         = params[:ep_use]
    ep_width       = params[:ep_width]
    ep_height      = params[:ep_height]
    model    = Sketchup.active_model
    entities = model.active_entities
    unless validate_dimensions(width, depth, kick_height, thickness, door_thickness, body_height)
      return
    end
    back_thickness = 5.mm
    rail_height    = 70.mm
    notch_height   = 60.mm
    inner_width = width - (thickness * 2)
    if inner_width <= 0
      UI.messagebox("가로폭이 몸통 두께보다 너무 작습니다.")
      return
    end
    panel_depth = depth - thickness - back_thickness
    if panel_depth <= 0
      UI.messagebox("깊이 값이 너무 작습니다.")
      return
    end
    body_z          = kick_height
    back_y          = depth - thickness - back_thickness
    rear_rail_y     = depth - thickness
    rear_rail_z     = body_z + body_height - rail_height
    front_support_z = body_z + body_height - notch_height - thickness
    center_post_width  = 70.mm
    center_post_x      = (width - center_post_width) / 2.0
    center_post_z      = body_z + thickness
    center_post_height = front_support_z - center_post_z
    add_center_post = width > 800.mm
    model.start_operation(PLUGIN_NAME, true)
    begin
      cabinet_group = entities.add_group
      cabinet_group.name = "싱크대장"
      cabinet_ents = cabinet_group.entities
      body_groups   = []
      door_groups   = []
      ep_groups     = []
      filler_groups = []
      left_side = add_left_side_panel(cabinet_ents, body_z, depth, body_height, thickness, mokchanel_type)
      body_groups << left_side
      right_side = add_right_side_panel(cabinet_ents, width, body_z, depth, body_height, thickness, mokchanel_type)
      body_groups << right_side
      bottom_panel = add_box(cabinet_ents, "하부판", thickness, 0, body_z, inner_width, panel_depth, thickness)
      body_groups << bottom_panel
      back_panel = add_box(cabinet_ents, "뒷판", thickness, back_y, body_z, inner_width, back_thickness, body_height)
      body_groups << back_panel
      rear_rail = add_box(cabinet_ents, "뒤상부보강대", thickness, rear_rail_y, rear_rail_z, inner_width, thickness, rail_height)
      body_groups << rear_rail
      mok_lower_rail = add_box(cabinet_ents, "목찬넬하부보강대", thickness, 0, front_support_z, inner_width, 70.mm, thickness)
      body_groups << mok_lower_rail
      if add_center_post && center_post_height > 0
        center_post = add_box(cabinet_ents, "전면중앙기둥", center_post_x, 0, center_post_z, center_post_width, thickness, center_post_height)
        body_groups << center_post
      end
      filler_height    = body_height if filler_height <= 0
      front_offset     = 2.mm
      door_front_y     = -(door_thickness + front_offset)
      case filler_use.to_s
      when "left"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      when "right"
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      when "both"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, door_front_y, body_z, filler_width, filler_depth, filler_height)
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      end
      ep_height  = kick_height + body_height if ep_height <= 0
      ep_front_y = -(door_thickness + front_offset)
      case ep_use.to_s
      when "left"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
      when "right"
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      when "both"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      end
      door_groups = add_doors(cabinet_ents, width, body_z, body_height, door_thickness, door_count, door_options, mokchanel_type)
      # 목찬넬 부재 생성 (하부장도어 색상 적용)
      mokchanel_grp = add_mokchanel_rail(cabinet_ents, mokchanel_type, width, body_z, body_height, thickness)
      door_groups << mokchanel_grp if mokchanel_grp
      apply_cabinet_materials({ body: body_groups, door: door_groups, ep: ep_groups, filler: filler_groups }, material_rows || {}, :lower)
      cabinet_instance = cabinet_group.to_component
      # 몸통 기준 스냅 bounds 저장
      write_snap_bounds(
        cabinet_instance,
        0.mm, 0.mm, 0.mm,
        width, depth, kick_height + body_height
      )
      write_snap_bounds(
        cabinet_instance.definition,
        0.mm, 0.mm, 0.mm,
        width, depth, kick_height + body_height
      )
      model.commit_operation
      start_placement_tool(cabinet_instance, true)
    rescue => e
      model.abort_operation
      UI.messagebox("오류 발생 : #{e.message}\n\n#{e.backtrace.first}")
    end
  end
  # -----------------------------
  # 하부수납장 생성
  # -----------------------------
  def self.create_lower_storage_cabinet(params)
    width          = params[:width]
    depth          = params[:depth]
    kick_height    = params[:kick_height]
    thickness      = params[:thickness]
    door_thickness = params[:door_thickness]
    body_height    = params[:body_height]
    door_count     = params[:door_count]
    door_options   = params[:door_options]
    mokchanel_type = params[:mokchanel_type]
    material_rows  = params[:material_rows]
    filler_use     = params[:filler_use]
    filler_width   = params[:filler_width]
    filler_depth   = params[:filler_depth]
    filler_height  = params[:filler_height]
    ep_use         = params[:ep_use]
    ep_width       = params[:ep_width]
    ep_height      = params[:ep_height]
    shelf_count    = params[:shelf_count].to_i
    shelf_width    = params[:shelf_width]
    shelf_depth    = params[:shelf_depth]
    model    = Sketchup.active_model
    entities = model.active_entities
    unless validate_dimensions(width, depth, kick_height, thickness, door_thickness, body_height)
      return
    end
    back_thickness = 5.mm
    rail_height    = 70.mm
    notch_height   = 60.mm
    inner_width = width - (thickness * 2)
    if inner_width <= 0
      UI.messagebox("가로폭이 몸통 두께보다 너무 작습니다.")
      return
    end
    panel_depth = depth - thickness - back_thickness
    if panel_depth <= 0
      UI.messagebox("깊이 값이 너무 작습니다.")
      return
    end
    body_z          = kick_height
    back_y          = depth - thickness - back_thickness
    rear_rail_y     = back_y - rail_height
    rear_rail_z     = body_z + body_height - thickness
    front_support_z = body_z + body_height - notch_height - thickness
    center_post_width  = 70.mm
    center_post_x      = (width - center_post_width) / 2.0
    center_post_z      = body_z + thickness
    center_post_height = front_support_z - center_post_z
    add_center_post = width > 800.mm
    model.start_operation(PLUGIN_NAME + " - lower storage", true)
    begin
      cabinet_group = entities.add_group
      cabinet_group.name = "하부수납장"
      cabinet_ents = cabinet_group.entities
      body_groups   = []
      door_groups   = []
      ep_groups     = []
      filler_groups = []
      left_side = add_left_side_panel(cabinet_ents, body_z, depth, body_height, thickness, mokchanel_type)
      body_groups << left_side
      right_side = add_right_side_panel(cabinet_ents, width, body_z, depth, body_height, thickness, mokchanel_type)
      body_groups << right_side
      bottom_panel = add_box(cabinet_ents, "하부판", thickness, 0, body_z, inner_width, panel_depth, thickness)
      body_groups << bottom_panel
      back_panel = add_box(cabinet_ents, "뒷판", thickness, back_y, body_z, inner_width, back_thickness, body_height)
      body_groups << back_panel
      rear_rail = add_box(cabinet_ents, "뒤상부보강대", thickness, rear_rail_y, rear_rail_z, inner_width, rail_height, thickness)
      body_groups << rear_rail
      mok_lower_rail = add_box(cabinet_ents, "목찬넬하부보강대", thickness, 0, front_support_z, inner_width, 70.mm, thickness)
      body_groups << mok_lower_rail
      add_shelves(cabinet_ents, thickness, body_z, front_support_z, shelf_count, shelf_width, shelf_depth, body_groups)
      if add_center_post && center_post_height > 0
        center_post = add_box(cabinet_ents, "전면중앙기둥", center_post_x, 0, center_post_z, center_post_width, thickness, center_post_height)
        body_groups << center_post
      end
      filler_height    = body_height if filler_height <= 0
      front_offset     = 2.mm
      door_front_y     = -(door_thickness + front_offset)
      case filler_use.to_s
      when "left"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      when "right"
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      when "both"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, door_front_y, body_z, filler_width, filler_depth, filler_height)
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, door_front_y, body_z, filler_width, filler_depth, filler_height)
      end
      ep_height  = kick_height + body_height if ep_height <= 0
      ep_front_y = -(door_thickness + front_offset)
      case ep_use.to_s
      when "left"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
      when "right"
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      when "both"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      end
      door_groups = add_doors(cabinet_ents, width, body_z, body_height, door_thickness, door_count, door_options, mokchanel_type)
      # 목찬넬 부재 생성 (하부장도어 색상 적용)
      mokchanel_grp = add_mokchanel_rail(cabinet_ents, mokchanel_type, width, body_z, body_height, thickness)
      door_groups << mokchanel_grp if mokchanel_grp
      apply_cabinet_materials({ body: body_groups, door: door_groups, ep: ep_groups, filler: filler_groups }, material_rows || {}, :lower)
      cabinet_instance = cabinet_group.to_component
      write_snap_bounds(
        cabinet_instance,
        0.mm, 0.mm, 0.mm,
        width, depth, kick_height + body_height
      )
      write_snap_bounds(
        cabinet_instance.definition,
        0.mm, 0.mm, 0.mm,
        width, depth, kick_height + body_height
      )
      model.commit_operation
      start_placement_tool(cabinet_instance, true)
    rescue => e
      model.abort_operation
      UI.messagebox("오류 발생 : #{e.message}\n\n#{e.backtrace.first}")
    end
  end
  # -----------------------------
  # 전자레인지장 생성
  # open_height / body_height 는 UI에서 직접 입력받음 (각각 독립 수정 가능)
  # -----------------------------
  def self.create_microwave_cabinet(params)
    width           = params[:width]
    depth           = params[:depth]
    kick_height     = params[:kick_height]
    thickness       = params[:thickness]
    door_thickness  = params[:door_thickness]
    material_rows   = params[:material_rows]
    filler_use      = params[:filler_use]
    filler_width    = params[:filler_width]
    filler_depth    = params[:filler_depth]
    filler_height   = params[:filler_height]
    ep_use          = params[:ep_use]
    ep_width        = params[:ep_width]
    ep_height       = params[:ep_height]
    mokchanel_type  = params[:mokchanel_type]
    model    = Sketchup.active_model
    entities = model.active_entities
    counter_height  = params[:counter_height]
    top_thickness   = params[:top_thickness]
    open_enabled    = !!params[:open_enabled]
    cabinet_enabled = !!params[:cabinet_enabled]
    # open_height / body_height 는 UI에서 직접 입력받은 값 사용
    # open_depth 는 depth - 30mm (오픈박스 깊이를 30mm 줄임)
    open_height = params[:open_height].to_f > 0 ? params[:open_height] : 500.mm
    open_depth  = depth - 30.mm
    unless open_enabled || cabinet_enabled
      UI.messagebox("오픈박스 또는 하부장을 하나 이상 선택해주세요.")
      return
    end
    if width <= 0
      UI.messagebox("가로값이 0 이하입니다.")
      return
    end
    if depth <= 0
      UI.messagebox("깊이값이 0 이하입니다.")
      return
    end
    if kick_height < 0
      UI.messagebox("걸레받이 높이는 0 이상이어야 합니다.")
      return
    end
    if thickness <= 0
      UI.messagebox("몸통 자재 두께가 0 이하입니다.")
      return
    end
    if door_thickness <= 0
      UI.messagebox("도어 자재 두께가 0 이하입니다.")
      return
    end
    if open_enabled && open_height <= 0
      UI.messagebox("오픈박스 높이가 0 이하입니다. (깊이값이 너무 작습니다)")
      return
    end
    if open_enabled && open_depth <= 0
      UI.messagebox("오픈박스 깊이가 0 이하입니다.")
      return
    end
    if width <= (thickness * 2)
      UI.messagebox("가로폭이 몸통 두께보다 너무 작습니다.")
      return
    end
    lower_back_thickness = 5.mm
    open_back_thickness  = 18.mm
    inner_width          = width - (thickness * 2)
    if inner_width <= 0
      UI.messagebox("내부 가로폭이 0 이하입니다.")
      return
    end
    body_height =
      if cabinet_enabled && params[:lower_height].to_f > 0
        params[:lower_height]
      elsif cabinet_enabled && open_enabled
        counter_height - top_thickness - kick_height - open_height
      elsif cabinet_enabled
        counter_height - top_thickness - kick_height
      else
        0.mm
      end
    if cabinet_enabled && body_height <= 0
      UI.messagebox("전자레인지장 하부 몸통 높이가 0 이하입니다.")
      return
    end
    total_stack_height = 0.mm
    total_stack_height += body_height if cabinet_enabled
    total_stack_height += open_height if open_enabled
    lower_body_z = kick_height
    open_z = if cabinet_enabled
               lower_body_z + body_height
             else
               kick_height
             end
    lower_bottom_y     = 30.mm
    lower_back_y       = depth - thickness - lower_back_thickness
    lower_bottom_depth = lower_back_y - lower_bottom_y
    if cabinet_enabled && lower_bottom_depth <= 0
      UI.messagebox("하부판 깊이 값이 너무 작습니다.")
      return
    end
    open_back_y = open_depth - open_back_thickness
    if open_enabled && open_back_y <= 0
      UI.messagebox("오픈박스 뒤판 위치 계산이 잘못되었습니다.")
      return
    end
    drawer_count         = [params[:drawer_count].to_i, 1].max
    drawer_front_options = params[:drawer_front_options] || []
    model.start_operation(PLUGIN_NAME + " - microwave cabinet", true)
    begin
      cabinet_group = entities.add_group
      cabinet_group.name = "전자레인지장"
      cabinet_ents = cabinet_group.entities
      body_groups      = []
      open_body_groups = []
      mokchanel_groups = []
      door_groups      = []
      ep_groups        = []
      filler_groups    = []
      # -------------------------
      # 하부장
      # -------------------------
      if cabinet_enabled
        lower_result = build_mw_lower_cabinet(
          cabinet_ents,
          {
            width: width,
            depth: depth,
            body_z: lower_body_z,
            body_height: body_height,
            thickness: thickness,
            door_thickness: door_thickness,
            mokchanel_type: mokchanel_type,
            drawer_count: drawer_count,
            drawer_front_options: drawer_front_options
          }
        )
        body_groups.concat(lower_result[:body_groups])
        mokchanel_groups.concat(lower_result[:mokchanel_groups])
        door_groups.concat(lower_result[:door_groups])
      end
      # -------------------------
      # 오픈박스
      # -------------------------
      if open_enabled
        # 오픈박스 앞면 = 도어 앞라인과 동일선
        front_offset    = 2.mm
        open_front_y    = -(door_thickness + front_offset)
        open_side_depth = open_depth - open_front_y
        open_left = add_box(cabinet_ents, "오픈박스좌측판", 0, open_front_y, open_z, thickness, open_side_depth, open_height)
        open_body_groups << open_left
        open_right = add_box(cabinet_ents, "오픈박스우측판", width - thickness, open_front_y, open_z, thickness, open_side_depth, open_height)
        open_body_groups << open_right
        open_bottom = add_box(cabinet_ents, "오픈박스하판", thickness, open_front_y, open_z, inner_width, open_side_depth, thickness)
        open_body_groups << open_bottom
        open_top = add_box(cabinet_ents, "오픈박스상판", thickness, open_front_y, open_z + open_height - thickness, inner_width, open_side_depth, thickness)
        open_body_groups << open_top
        open_back = add_box(
          cabinet_ents,
          "오픈박스뒤판",
          thickness,
          open_back_y,
          open_z + thickness,
          inner_width,
          open_back_thickness,
          open_height - (thickness * 2)
        )
        open_body_groups << open_back
      end
      # -------------------------
      # FILLER
      # -------------------------
      filler_height = total_stack_height if filler_height <= 0
      front_offset     = 2.mm
      drawer_front_y   = -(door_thickness + front_offset)
      filler_z         = cabinet_enabled ? lower_body_z : open_z
      case filler_use.to_s
      when "left"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, drawer_front_y, filler_z, filler_width, filler_depth, filler_height)
      when "right"
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, drawer_front_y, filler_z, filler_width, filler_depth, filler_height)
      when "both"
        filler_groups << add_filler(cabinet_ents, "좌측 FILLER", -filler_width, drawer_front_y, filler_z, filler_width, filler_depth, filler_height)
        filler_groups << add_filler(cabinet_ents, "우측 FILLER", width, drawer_front_y, filler_z, filler_width, filler_depth, filler_height)
      end
      # -------------------------
      # EP
      # -------------------------
      ep_height = kick_height + total_stack_height if ep_height <= 0
      ep_front_y = -(door_thickness + front_offset)
      case ep_use.to_s
      when "left"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
      when "right"
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      when "both"
        ep_groups << add_ep_panel(cabinet_ents, "좌측 EP", -thickness, ep_front_y, 0, thickness, ep_width, ep_height)
        ep_groups << add_ep_panel(cabinet_ents, "우측 EP", width, ep_front_y, 0, thickness, ep_width, ep_height)
      end
      material_rows ||= {}
      lower_body_row = pick_material_row(material_rows, "mat_lower_body")
      lower_open_row = pick_material_row(material_rows, "mat_lower_open", "mat_lower_body")
      lower_door_row = pick_material_row(material_rows, "mat_lower_door")
      lower_epf_row  = pick_material_row(material_rows, "mat_lower_epf")
      lower_body_material = resolve_material(
        lower_body_row["mode"].to_s,
        lower_body_row["color"].to_s,
        lower_body_row["texture"].to_s,
        "VRZ_MW_LOWER_BODY"
      )
      lower_open_material = resolve_material(
        lower_open_row["mode"].to_s,
        lower_open_row["color"].to_s,
        lower_open_row["texture"].to_s,
        "VRZ_MW_OPEN_BODY"
      )
      lower_door_material = resolve_material(
        lower_door_row["mode"].to_s,
        lower_door_row["color"].to_s,
        lower_door_row["texture"].to_s,
        "VRZ_MW_DOOR"
      )
      lower_epf_material = resolve_material(
        lower_epf_row["mode"].to_s,
        lower_epf_row["color"].to_s,
        lower_epf_row["texture"].to_s,
        "VRZ_MW_EPF"
      )
      Array(body_groups).each      { |grp| apply_material_recursive(grp, lower_body_material) } if lower_body_material
      Array(open_body_groups).each { |grp| apply_material_recursive(grp, lower_open_material) } if lower_open_material
      Array(mokchanel_groups).each { |grp| apply_material_recursive(grp, lower_door_material) } if lower_door_material
      Array(door_groups).each      { |grp| apply_material_recursive(grp, lower_door_material) } if lower_door_material
      Array(ep_groups).each        { |grp| apply_material_recursive(grp, lower_epf_material)  } if lower_epf_material
      Array(filler_groups).each    { |grp| apply_material_recursive(grp, lower_epf_material)  } if lower_epf_material
      cabinet_instance = cabinet_group.to_component
      total_height_for_snap = kick_height + total_stack_height
      write_snap_bounds(
        cabinet_instance,
        0.mm, 0.mm, 0.mm,
        width, depth, total_height_for_snap
      )
      write_snap_bounds(
        cabinet_instance.definition,
        0.mm, 0.mm, 0.mm,
        width, depth, total_height_for_snap
      )
      model.commit_operation
      start_placement_tool(cabinet_instance, true)
    rescue => e
      model.abort_operation
      UI.messagebox("오류 발생 : #{e.message}\n\n#{e.backtrace.first}")
    end
  end
  # -----------------------------
  # UI
  # -----------------------------
  def self.show_dialog
    if @dialog && @dialog.visible?
      @dialog.bring_to_front
      return
    end
    @dialog = UI::HtmlDialog.new(
      dialog_title: PLUGIN_NAME,
      preferences_key: "VRZ_LowerCabinetStepFinal",
      scrollable: true,
      resizable: true,
      width: 1320,
      height: 980,
      style: UI::HtmlDialog::STYLE_DIALOG
    )
    html = <<~HTML
      <!DOCTYPE html>
      <html lang="ko">
      <head>
        <meta charset="UTF-8">
        <title>#{PLUGIN_NAME}</title>
        <style>
          * { box-sizing: border-box; }
          body {
            font-family: Arial, sans-serif;
            font-size: 9px;
            margin: 4px;
            background: #f5f6f8;
            color: #222;
          }
          h2 {
            margin: 0 0 4px 0;
            font-size: 13px;
            text-align: center;
          }
          .section {
            background: #ffffff;
            border: 1px solid #d9d9d9;
            border-radius: 4px;
            padding: 3px;
            margin-bottom: 4px;
          }
          .module-menu-wrap {
            display: grid;
            grid-template-columns: 1fr;
            gap: 3px;
            margin-bottom: 4px;
          }
          .module-row {
            display: grid;
            gap: 2px;
          }
          .module-row.upper {
            grid-template-columns: repeat(5, 1fr);
          }
          .module-row.lower {
            grid-template-columns: repeat(6, 1fr);
          }
          .module-btn {
            height: 26px;
            border: 1px solid #cfd4dc;
            border-radius: 3px;
            background: #fff;
            font-size: 9px;
            font-weight: bold;
            cursor: pointer;
          }
          .module-btn.upper-btn {
            color: #1f5fbf;
            background: #eef6ff;
          }
          .module-btn.lower-btn {
            color: #8a4a00;
            background: #fff5e8;
          }
          .module-btn.active {
            border-color: #2f69ff;
            box-shadow: inset 0 0 0 1px #2f69ff;
          }
          .module-btn.dragging {
            opacity: 0.45;
          }
          .module-row.drag-over {
            outline: 1px dashed #2f69ff;
            outline-offset: 2px;
          }
          .selected-module-title {
            margin: 4px 0;
            height: 30px;
            line-height: 30px;
            text-align: center;
            font-size: 12px;
            font-weight: bold;
            border: 1px solid #d0d5dd;
            border-radius: 4px;
            background: #eef3ff;
            color: #2f69ff;
          }
          .hidden-block {
            display: none !important;
          }
          .calc-wrap {
            display: grid;
            grid-template-columns: 0.82fr 0.82fr 0.82fr 1.1fr;
            gap: 4px;
            margin-bottom: 3px;
            align-items: stretch;
          }
          .calc-card {
            background: #fff;
            border: 1px solid #d8d8d8;
            border-radius: 4px;
            overflow: hidden;
            display: flex;
            flex-direction: column;
          }
          .calc-card-title {
            height: 30px;
            min-height: 30px;
            max-height: 30px;
            line-height: 30px;
            text-align: center;
            font-size: 11px;
            font-weight: bold;
            border-bottom: 1px solid #d8d8d8;
          }
          .layout-title { background: #f1f3f6; }
          .base-title { background: #eef8ef; }
          .wall-title { background: #eef7ff; }
          .material-title { background: #f9f3e8; }
          .calc-card-body {
            padding: 0;
            flex: 1;
          }
          table.calc-table {
            width: 100%;
            border-collapse: collapse;
            table-layout: fixed;
          }
          .calc-table td {
            border: 1px solid #cfcfcf;
            padding: 0;
            height: 18px;
          }
          .label-cell {
            background: #f0f0f0;
            font-weight: bold;
            padding: 0 2px !important;
            width: 70%;
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
            font-size: 9px;
          }
          .input-cell, .auto-cell { width: 30%; }
          .calc-input, .calc-output {
            width: 100%;
            height: 18px;
            box-sizing: border-box;
            border: none;
            outline: none;
            font-size: 9px;
            padding: 0 2px;
            background: #fff;
          }
          .calc-input.yellow {
            background: #fff35c;
            font-weight: bold;
            color: #d10000;
          }
          .yellow-select {
            background: #fff35c !important;
            color: #d10000 !important;
            font-weight: bold;
          }
          .calc-output {
            background: #dfe4ea;
            color: #111;
            font-weight: bold;
          }
          .material-card { padding: 2px; }
          .material-list {
            display: flex;
            flex-direction: column;
            gap: 2px;
          }
          .material-row {
            display: grid;
            grid-template-columns: 72px 42px 1fr 22px;
            gap: 2px;
            align-items: center;
          }
          .material-name {
            font-weight: bold;
            font-size: 8px;
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
          }
          .material-mode, .material-color, .material-path {
            width: 100%;
            height: 17px;
            font-size: 8px;
            box-sizing: border-box;
            padding: 0 1px;
          }
          .material-value-wrap { min-width: 0; }
          .material-image-wrap {
            display: grid;
            grid-template-columns: 1fr 24px;
            gap: 1px;
            align-items: center;
          }
          .mini-preview {
            width: 22px;
            height: 17px;
            border: 1px solid #cfd4dc;
            border-radius: 2px;
            background: linear-gradient(135deg, #eeeeee, #cccccc);
            background-size: cover;
            background-position: center;
            background-repeat: no-repeat;
          }
          .hidden-row { display: none !important; }
          .hint {
            color: #666;
            font-size: 8px;
            margin-top: 2px;
            line-height: 1.2;
          }
          .main-grid {
            display: grid;
            grid-template-columns: 0.95fr 1.45fr 0.8fr 0.9fr;
            gap: 4px;
            margin-top: 4px;
            align-items: start;
          }
          .ui-card {
            border: 1px solid #d7d7d7;
            border-radius: 4px;
            padding: 4px;
            background: #fff;
            display: flex;
            flex-direction: column;
            min-height: 96px;
          }
          .ui-title {
            height: 32px;
            min-height: 32px;
            max-height: 32px;
            line-height: 32px;
            text-align: center;
            font-weight: bold;
            font-size: 11px;
            margin: 0 0 6px 0;
            padding: 0;
            border-radius: 3px;
            overflow: hidden;
          }
          .cabinet-title { background: #eef8ef; }
          .door-title { background: #eef7ff; }
          .ep-title { background: #f3ecff; }
          .filler-title { background: #fff6ea; }
          .shelf-title { background: #eefcf5; }
          .ui-title-flex {
            display: grid;
            grid-template-columns: 1fr 72px;
            gap: 4px;
            align-items: start;
            margin-bottom: 6px;
          }
          .title-label {
            height: 32px;
            min-height: 32px;
            max-height: 32px;
            line-height: 32px;
            text-align: center;
            font-weight: bold;
            font-size: 11px;
            padding: 0;
            border-radius: 3px;
            overflow: hidden;
          }
          .header-row {
            display: grid;
            gap: 3px;
            text-align: center;
            font-weight: bold;
            margin: 0 0 4px 0;
            align-items: center;
            height: 24px;
            min-height: 24px;
            max-height: 24px;
          }
          .value-row {
            display: grid;
            gap: 3px;
            margin: 0 0 3px 0;
            align-items: center;
            min-height: 24px;
          }
          .size-grid { grid-template-columns: 1fr 1fr 1fr; }
          .size-grid-2 { grid-template-columns: 1fr 1fr; }
          .ep-grid { grid-template-columns: 1fr 1fr; }
          .filler-grid { grid-template-columns: 1fr 1fr 1fr; }
          input, select, button {
            box-sizing: border-box;
            width: 100%;
            height: 24px;
            min-height: 24px;
            max-height: 24px;
            padding: 2px 4px;
            font-size: 9px;
            border-radius: 3px;
            border: 1px solid #cfd4dc;
            background: #fff;
            margin: 0;
          }
          #door_count_sink, #ep_use_sink, #filler_use_sink,
          #door_count_storage, #ep_use_storage, #filler_use_storage, #shelf_count_storage,
          #drawer_count_mw, #ep_use_mw, #filler_use_mw {
            height: 32px;
            min-height: 32px;
            max-height: 32px;
          }
          .mini-btn {
            padding: 0;
            height: 17px;
            min-height: 17px;
            max-height: 17px;
            font-size: 8px;
            border-radius: 2px;
            cursor: pointer;
            background: #ffffff;
          }
          .btn-wrap {
            display: grid;
            grid-template-columns: 1fr;
            gap: 4px;
            margin-top: 4px;
          }
          .primary {
            background: #2f69ff;
            color: white;
            border: none;
            font-weight: bold;
            height: 24px;
          }
          .door-table {
            display: grid;
            grid-template-columns: 54px 48px 48px 1fr 1fr;
            gap: 3px;
            align-items: center;
          }
          .mw-drawer-table {
            grid-template-columns: 54px 48px 48px 1fr !important;
          }
          .door-table.header {
            height: 24px;
            min-height: 24px;
            max-height: 24px;
            margin: 0 0 4px 0;
            font-weight: bold;
            text-align: center;
          }
          .door-table.row {
            height: 24px;
            min-height: 24px;
            max-height: 24px;
            margin: 0 0 3px 0;
          }
          .door-label {
            height: 24px;
            min-height: 24px;
            max-height: 24px;
            display: flex;
            align-items: center;
            justify-content: center;
            font-weight: bold;
            background: #f4f4f4;
            border: 1px solid #ddd;
            border-radius: 3px;
            line-height: 24px;
            overflow: hidden;
          }
          .door-spacer {
            height: 24px;
            min-height: 24px;
            max-height: 24px;
          }
          .door-cell-head {
            height: 24px;
            min-height: 24px;
            max-height: 24px;
            display: flex;
            align-items: center;
            justify-content: center;
            line-height: 24px;
          }
          .sub-block {
            margin-top: 6px;
            padding-top: 6px;
            border-top: 1px solid #dddddd;
          }
          @media (max-width: 980px) {
            .calc-wrap { grid-template-columns: 1fr 1fr; }
            .main-grid { grid-template-columns: 1fr 1fr; }
            .module-row.upper, .module-row.lower { grid-template-columns: repeat(3, 1fr); }
          }
          @media (max-width: 720px) {
            .calc-wrap, .main-grid, .module-row.upper, .module-row.lower {
              grid-template-columns: 1fr;
            }
          }
        </style>
      </head>
      <body>
        <h2>kitchen system cabinets</h2>
        <div class="section">
          <div class="module-menu-wrap">
            <div class="module-row upper">
              <button type="button" class="module-btn upper-btn" data-module="upper_storage">상부수납장</button>
              <button type="button" class="module-btn upper-btn" data-module="upper_open">상부오픈장</button>
              <button type="button" class="module-btn upper-btn" data-module="hood">후드장</button>
              <button type="button" class="module-btn upper-btn" data-module="fridge_tall">냉장고장</button>
              <button type="button" class="module-btn upper-btn" data-module="tall_unit">키큰장</button>
            </div>
            <div class="module-row lower">
              <button type="button" class="module-btn lower-btn active" data-module="sink_base">싱크대장</button>
              <button type="button" class="module-btn lower-btn" data-module="lower_storage">하부수납장</button>
              <button type="button" class="module-btn lower-btn" data-module="induction_base">인덕션장</button>
              <button type="button" class="module-btn lower-btn" data-module="drawer_base">서랍장</button>
              <button type="button" class="module-btn lower-btn" data-module="rice_base">밥통장</button>
              <button type="button" class="module-btn lower-btn" data-module="mw_base">전자레인지장</button>
            </div>
          </div>
        </div>
        <div class="section">
          <div class="calc-wrap">
            <div class="calc-card">
              <div class="calc-card-title layout-title">Layout</div>
              <div class="calc-card-body">
                <table class="calc-table">
                  <tr>
                    <td class="label-cell">천정(H)</td>
                    <td class="input-cell"><input id="ceiling_height" class="calc-input yellow" type="number" value="2300"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">무몰딩(H)</td>
                    <td class="input-cell"><input id="no_molding_height" class="calc-input yellow" type="number" value="20"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">써라운딩(H)</td>
                    <td class="input-cell"><input id="surrounding_height" class="calc-input yellow" type="number" value="0"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">상부장도어(H)</td>
                    <td class="auto-cell"><input id="upper_door_height" class="calc-output" type="text" value="" readonly></td>
                  </tr>
                  <tr>
                    <td class="label-cell">미드웨이(H)</td>
                    <td class="auto-cell"><input id="midway_height" class="calc-output" type="text" value="" readonly></td>
                  </tr>
                  <tr>
                    <td class="label-cell">상판높이(H)</td>
                    <td class="auto-cell"><input id="counter_height" class="calc-output" type="text" value="" readonly></td>
                  </tr>
                </table>
              </div>
            </div>
            <div class="calc-card">
              <div class="calc-card-title base-title">Base Cabinet</div>
              <div class="calc-card-body">
                <table class="calc-table">
                  <tr>
                    <td class="label-cell">상판높이(H)</td>
                    <td class="input-cell"><input id="counter_height_input" class="calc-input yellow" type="number" value="900"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">인조대리석(T)</td>
                    <td class="input-cell"><input id="top_thickness" class="calc-input yellow" type="number" value="12"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">하부장(H)</td>
                    <td class="auto-cell"><input id="lower_height" class="calc-output" type="text" value="" readonly></td>
                  </tr>
                  <tr>
                    <td class="label-cell">걸레받이(H)</td>
                    <td class="input-cell"><input id="kick_height" class="calc-input yellow" type="number" value="100"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">목찬넬 타입</td>
                    <td class="input-cell">
                      <select id="mokchanel_type" class="calc-output yellow-select">
                        <option value="L" selected>L타입</option>
                        <option value="I">I타입</option>
                        <option value="U">U타입</option>
                      </select>
                    </td>
                  </tr>
                </table>
              </div>
            </div>
            <div class="calc-card">
              <div class="calc-card-title wall-title">Wall Cabinet</div>
              <div class="calc-card-body">
                <table class="calc-table">
                  <tr>
                    <td class="label-cell">상부장도어(H)</td>
                    <td class="input-cell"><input id="upper_door_height_input" class="calc-input yellow" type="number" value="700"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">상부장 몸통(H)</td>
                    <td class="auto-cell"><input id="upper_body_height" class="calc-output" type="text" value="" readonly></td>
                  </tr>
                  <tr>
                    <td class="label-cell">상부장 조명판(H)</td>
                    <td class="input-cell"><input id="upper_light_panel_height" class="calc-input yellow" type="number" value="20"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">상부장 도어내리기(H)</td>
                    <td class="input-cell"><input id="upper_door_drop_height" class="calc-input yellow" type="number" value="20"></td>
                  </tr>
                  <tr>
                    <td class="label-cell">몸통 자재</td>
                    <td class="input-cell">
                      <select id="carcase_thickness" class="calc-output yellow-select">
                        <option value="15">15T</option>
                        <option value="18" selected>18T</option>
                      </select>
                    </td>
                  </tr>
                  <tr>
                    <td class="label-cell">도어 자재</td>
                    <td class="input-cell">
                      <select id="door_thickness" class="calc-output yellow-select">
                        <option value="15">15T</option>
                        <option value="18" selected>18T</option>
                      </select>
                    </td>
                  </tr>
                </table>
              </div>
            </div>
            <div class="calc-card material-card">
              <div class="calc-card-title material-title">Material</div>
              <div class="material-list">
                <div class="material-row">
                  <div class="material-name">상부장 몸통</div>
                  <select class="material-mode" id="mat_upper_body_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_upper_body_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5">아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc" selected>그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_upper_body_image_wrap">
                      <input type="text" id="mat_upper_body_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_upper_body_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_upper_body_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">상부 오픈장</div>
                  <select class="material-mode" id="mat_upper_open_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_upper_open_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_upper_open_image_wrap">
                      <input type="text" id="mat_upper_open_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_upper_open_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_upper_open_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">상부장 도어</div>
                  <select class="material-mode" id="mat_upper_door_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_upper_door_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_upper_door_image_wrap">
                      <input type="text" id="mat_upper_door_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_upper_door_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_upper_door_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">상부 EP/FILLER</div>
                  <select class="material-mode" id="mat_upper_epf_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_upper_epf_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_upper_epf_image_wrap">
                      <input type="text" id="mat_upper_epf_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_upper_epf_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_upper_epf_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">상부장 조명판</div>
                  <select class="material-mode" id="mat_upper_light_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_upper_light_color">
                      <option value="#f5f5f5" selected>화이트</option>
                      <option value="#e8e1d5">아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_upper_light_image_wrap">
                      <input type="text" id="mat_upper_light_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_upper_light_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_upper_light_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">상판 인조대리석</div>
                  <select class="material-mode" id="mat_top_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_top_color">
                      <option value="#f5f5f5" selected>화이트</option>
                      <option value="#e8e1d5">아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_top_image_wrap">
                      <input type="text" id="mat_top_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_top_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_top_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">하부장 몸통</div>
                  <select class="material-mode" id="mat_lower_body_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_lower_body_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5">아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc" selected>그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_lower_body_image_wrap">
                      <input type="text" id="mat_lower_body_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_lower_body_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_lower_body_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">하부 오픈장</div>
                  <select class="material-mode" id="mat_lower_open_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_lower_open_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_lower_open_image_wrap">
                      <input type="text" id="mat_lower_open_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_lower_open_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_lower_open_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">하부장 도어</div>
                  <select class="material-mode" id="mat_lower_door_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_lower_door_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_lower_door_image_wrap">
                      <input type="text" id="mat_lower_door_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_lower_door_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_lower_door_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">하부 EP/FILLER</div>
                  <select class="material-mode" id="mat_lower_epf_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_lower_epf_color">
                      <option value="#f5f5f5">화이트</option>
                      <option value="#e8e1d5" selected>아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_lower_epf_image_wrap">
                      <input type="text" id="mat_lower_epf_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_lower_epf_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_lower_epf_preview"></div>
                </div>
                <div class="material-row">
                  <div class="material-name">걸레받이</div>
                  <select class="material-mode" id="mat_kick_mode">
                    <option value="color" selected>칼라</option>
                    <option value="image">이미지</option>
                  </select>
                  <div class="material-value-wrap">
                    <select class="material-color" id="mat_kick_color">
                      <option value="#f5f5f5" selected>화이트</option>
                      <option value="#e8e1d5">아이보리</option>
                      <option value="#d8d0c4">베이지</option>
                      <option value="#bfc5cc">그레이</option>
                      <option value="#8b5e3c">브라운</option>
                      <option value="#2b2b2b">블랙</option>
                    </select>
                    <div class="material-image-wrap hidden-row" id="mat_kick_image_wrap">
                      <input type="text" id="mat_kick_texture" class="material-path" placeholder="경로" readonly>
                      <button type="button" class="mini-btn" onclick="pickTexture('mat_kick_texture')">선택</button>
                    </div>
                  </div>
                  <div class="mini-preview" id="mat_kick_preview"></div>
                </div>
              </div>
            </div>
          </div>
          <div class="hint">노란색 칸은 직접 입력, 회색 칸은 자동 계산 또는 선택값입니다.</div>
          <div class="hint">L타입 = 측판 40x60 따내기 / I타입 = 측판 18x60 따내기 + 도어 상부 안쪽 3mm 남기고 15x15 챔퍼 / U타입 = 측판 18x60 따내기</div>
        </div>
        <div id="selected_module_title" class="selected-module-title">싱크대장</div>
        <!-- ======================== 싱크대장 ======================== -->
        <div id="lower_cards_wrap_sink">
          <div class="main-grid">
            <div class="ui-card">
              <div class="ui-title cabinet-title">Cabinet</div>
              <div class="header-row size-grid">
                <div>W</div><div>D</div><div>H</div>
              </div>
              <div class="value-row size-grid">
                <input id="width_sink" type="number" value="1000">
                <input id="depth_sink" type="number" value="580">
                <input id="body_height_sink" type="number" value="0" readonly>
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label door-title">Door</div>
                <select id="door_count_sink">
                  <option value="1">1개</option>
                  <option value="2" selected>2개</option>
                  <option value="3">3개</option>
                  <option value="4">4개</option>
                </select>
              </div>
              <div class="door-table header">
                <div class="door-spacer"></div>
                <div class="door-cell-head">W</div>
                <div class="door-cell-head">H</div>
                <div class="door-cell-head">경첩</div>
                <div class="door-cell-head">상태</div>
              </div>
              <div id="door_row_sink_1" class="door-table row">
                <div class="door-label">도어1</div>
                <input id="door_sink_1_width_reduce" type="number" value="4">
                <input id="door_sink_1_height_reduce" type="number" value="25">
                <select id="door_sink_1_hinge"><option value="left" selected>좌경첩</option><option value="right">우경첩</option></select>
                <select id="door_sink_1_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_sink_2" class="door-table row">
                <div class="door-label">도어2</div>
                <input id="door_sink_2_width_reduce" type="number" value="4">
                <input id="door_sink_2_height_reduce" type="number" value="25">
                <select id="door_sink_2_hinge"><option value="left">좌경첩</option><option value="right" selected>우경첩</option></select>
                <select id="door_sink_2_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_sink_3" class="door-table row">
                <div class="door-label">도어3</div>
                <input id="door_sink_3_width_reduce" type="number" value="4">
                <input id="door_sink_3_height_reduce" type="number" value="25">
                <select id="door_sink_3_hinge"><option value="left" selected>좌경첩</option><option value="right">우경첩</option></select>
                <select id="door_sink_3_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_sink_4" class="door-table row">
                <div class="door-label">도어4</div>
                <input id="door_sink_4_width_reduce" type="number" value="4">
                <input id="door_sink_4_height_reduce" type="number" value="25">
                <select id="door_sink_4_hinge"><option value="left">좌경첩</option><option value="right" selected>우경첩</option></select>
                <select id="door_sink_4_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label ep-title">End Panel</div>
                <select id="ep_use_sink">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row ep-grid"><div>W</div><div>H</div></div>
              <div class="value-row ep-grid">
                <input id="ep_width_sink" type="number" value="650">
                <input id="ep_height_sink" type="number" value="0">
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label filler-title">Filler</div>
                <select id="filler_use_sink">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row filler-grid"><div>W</div><div>D</div><div>H</div></div>
              <div class="value-row filler-grid">
                <input id="filler_width_sink" type="number" value="20">
                <input id="filler_depth_sink" type="number" value="100">
                <input id="filler_height_sink" type="number" value="0">
              </div>
            </div>
          </div>
          <div class="section">
            <div class="hint">도어 수량은 1~4개까지만 표시됩니다.</div>
            <div class="hint">EP 높이는 기본으로 몸통+걸레받이, FILLER 높이는 몸통 높이를 따릅니다.</div>
            <div class="btn-wrap">
              <button type="button" class="primary" id="create_btn_sink">싱크대장 만들기</button>
            </div>
          </div>
        </div>
        <!-- ======================== 하부수납장 ======================== -->
        <div id="lower_cards_wrap_storage" class="hidden-block">
          <div class="main-grid">
            <div class="ui-card">
              <div class="ui-title cabinet-title">Cabinet</div>
              <div class="header-row size-grid"><div>W</div><div>D</div><div>H</div></div>
              <div class="value-row size-grid">
                <input id="width_storage" type="number" value="1000">
                <input id="depth_storage" type="number" value="580">
                <input id="body_height_storage" type="number" value="0" readonly>
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label door-title">Door</div>
                <select id="door_count_storage">
                  <option value="1">1개</option>
                  <option value="2" selected>2개</option>
                  <option value="3">3개</option>
                  <option value="4">4개</option>
                </select>
              </div>
              <div class="door-table header">
                <div class="door-spacer"></div>
                <div class="door-cell-head">W</div>
                <div class="door-cell-head">H</div>
                <div class="door-cell-head">경첩</div>
                <div class="door-cell-head">상태</div>
              </div>
              <div id="door_row_storage_1" class="door-table row">
                <div class="door-label">도어1</div>
                <input id="door_storage_1_width_reduce" type="number" value="4">
                <input id="door_storage_1_height_reduce" type="number" value="25">
                <select id="door_storage_1_hinge"><option value="left" selected>좌경첩</option><option value="right">우경첩</option></select>
                <select id="door_storage_1_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_storage_2" class="door-table row">
                <div class="door-label">도어2</div>
                <input id="door_storage_2_width_reduce" type="number" value="4">
                <input id="door_storage_2_height_reduce" type="number" value="25">
                <select id="door_storage_2_hinge"><option value="left">좌경첩</option><option value="right" selected>우경첩</option></select>
                <select id="door_storage_2_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_storage_3" class="door-table row">
                <div class="door-label">도어3</div>
                <input id="door_storage_3_width_reduce" type="number" value="4">
                <input id="door_storage_3_height_reduce" type="number" value="25">
                <select id="door_storage_3_hinge"><option value="left" selected>좌경첩</option><option value="right">우경첩</option></select>
                <select id="door_storage_3_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div id="door_row_storage_4" class="door-table row">
                <div class="door-label">도어4</div>
                <input id="door_storage_4_width_reduce" type="number" value="4">
                <input id="door_storage_4_height_reduce" type="number" value="25">
                <select id="door_storage_4_hinge"><option value="left">좌경첩</option><option value="right" selected>우경첩</option></select>
                <select id="door_storage_4_open"><option value="closed" selected>닫힘</option><option value="open">열림</option></select>
              </div>
              <div class="sub-block">
                <div class="ui-title-flex" style="margin-bottom:4px;">
                  <div class="title-label shelf-title">Shelf</div>
                  <select id="shelf_count_storage">
                    <option value="0" selected>없음</option>
                    <option value="1">1개</option>
                    <option value="2">2개</option>
                    <option value="3">3개</option>
                  </select>
                </div>
                <div class="header-row ep-grid"><div>W</div><div>D</div></div>
                <div class="value-row ep-grid">
                  <input id="shelf_width_storage" type="number" value="0">
                  <input id="shelf_depth_storage" type="number" value="0">
                </div>
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label ep-title">End Panel</div>
                <select id="ep_use_storage">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row ep-grid"><div>W</div><div>H</div></div>
              <div class="value-row ep-grid">
                <input id="ep_width_storage" type="number" value="650">
                <input id="ep_height_storage" type="number" value="0">
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label filler-title">Filler</div>
                <select id="filler_use_storage">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row filler-grid"><div>W</div><div>D</div><div>H</div></div>
              <div class="value-row filler-grid">
                <input id="filler_width_storage" type="number" value="20">
                <input id="filler_depth_storage" type="number" value="100">
                <input id="filler_height_storage" type="number" value="0">
              </div>
            </div>
          </div>
          <div class="section">
            <div class="hint">도어 수량은 1~4개까지만 표시됩니다.</div>
            <div class="hint">EP 높이는 기본으로 몸통+걸레받이, FILLER 높이는 몸통 높이를 따릅니다.</div>
            <div class="hint">선반 W / D는 자동 계산되며 필요하면 직접 수정할 수 있습니다.</div>
            <div class="btn-wrap">
              <button type="button" class="primary" id="create_btn_storage">하부수납장 만들기</button>
            </div>
          </div>
        </div>
        <!-- ======================== 전자레인지장 ======================== -->
        <div id="lower_cards_wrap_mw" class="hidden-block">
          <div class="main-grid">
            <div class="ui-card">
              <div style="display:grid;grid-template-columns:1fr 14px;align-items:center;gap:3px;margin-bottom:6px;">
                <div style="font-weight:bold;font-size:11px;color:#1f5fbf;background:#eef6ff;border-radius:3px;padding:0 4px;height:32px;line-height:32px;text-align:center;">Open Box</div>
                <input id="use_open_mw" type="checkbox" checked style="width:14px;height:14px;margin:0;">
              </div>
              <div class="header-row size-grid" style="height:24px;min-height:24px;max-height:24px;margin-bottom:4px;">
                <div>W</div><div>D</div><div>H</div>
              </div>
              <div class="value-row size-grid" style="margin-bottom:6px;">
                <input id="width_mw" type="number" value="500">
                <input id="depth_mw" type="number" value="500">
                <input id="open_height_mw" type="number" value="500">
              </div>
              <div style="display:grid;grid-template-columns:1fr 14px;align-items:center;gap:3px;margin-bottom:6px;border-top:1px solid #eee;padding-top:6px;">
                <div style="font-weight:bold;font-size:11px;color:#8a4a00;background:#fff5e8;border-radius:3px;padding:0 4px;height:32px;line-height:32px;text-align:center;">Lower Cabinet</div>
                <input id="use_cabinet_mw" type="checkbox" checked style="width:14px;height:14px;margin:0;">
              </div>
              <div class="header-row size-grid" style="height:24px;min-height:24px;max-height:24px;margin-bottom:4px;">
                <div>W</div><div>D</div><div>H</div>
              </div>
              <div class="value-row size-grid">
                <input id="width_mw_lower" type="number" value="500" readonly style="background:#dfe4ea;">
                <input id="depth_mw_lower" type="number" value="500" readonly style="background:#dfe4ea;">
                <input id="body_height_mw" type="number" value="288">
              </div>
            </div>
            <div class="ui-card">
              <div style="display:grid;grid-template-columns:1fr 72px;align-items:center;gap:4px;margin-bottom:6px;">
                <div class="title-label door-title" style="height:32px;line-height:32px;">Drawer Front</div>
                <select id="drawer_count_mw" style="height:32px;min-height:32px;max-height:32px;">
                  <option value="1" selected>1개</option>
                  <option value="2">2개</option>
                  <option value="3">3개</option>
                </select>
              </div>
              <div class="door-table header mw-drawer-table">
                <div class="door-spacer"></div>
                <div class="door-cell-head">W</div>
                <div class="door-cell-head">H</div>
                <div class="door-cell-head">State</div>
              </div>
              <div id="drawer_row_mw_1" class="door-table row mw-drawer-table">
                <div class="door-label">Front 1</div>
                <input id="drawer_mw_1_width_reduce" type="number" value="4">
                <input id="drawer_mw_1_height_reduce" type="number" value="25">
                <select id="drawer_mw_1_state">
                  <option value="closed" selected>closed</option>
                  <option value="open">open</option>
                </select>
              </div>
              <div id="drawer_row_mw_2" class="door-table row mw-drawer-table">
                <div class="door-label">Front 2</div>
                <input id="drawer_mw_2_width_reduce" type="number" value="4">
                <input id="drawer_mw_2_height_reduce" type="number" value="25">
                <select id="drawer_mw_2_state">
                  <option value="closed" selected>closed</option>
                  <option value="open">open</option>
                </select>
              </div>
              <div id="drawer_row_mw_3" class="door-table row mw-drawer-table">
                <div class="door-label">Front 3</div>
                <input id="drawer_mw_3_width_reduce" type="number" value="4">
                <input id="drawer_mw_3_height_reduce" type="number" value="25">
                <select id="drawer_mw_3_state">
                  <option value="closed" selected>closed</option>
                  <option value="open">open</option>
                </select>
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label ep-title">End Panel</div>
                <select id="ep_use_mw">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row ep-grid"><div>W</div><div>H</div></div>
              <div class="value-row ep-grid">
                <input id="ep_width_mw" type="number" value="650">
                <input id="ep_height_mw" type="number" value="0">
              </div>
            </div>
            <div class="ui-card">
              <div class="ui-title-flex">
                <div class="title-label filler-title">Filler</div>
                <select id="filler_use_mw">
                  <option value="no" selected>없음</option>
                  <option value="left">좌측</option>
                  <option value="right">우측</option>
                  <option value="both">양쪽</option>
                </select>
              </div>
              <div class="header-row filler-grid"><div>W</div><div>D</div><div>H</div></div>
              <div class="value-row filler-grid">
                <input id="filler_width_mw" type="number" value="20">
                <input id="filler_depth_mw" type="number" value="100">
                <input id="filler_height_mw" type="number" value="0">
              </div>
            </div>
          </div>
          <div class="section">
            <div class="hint">Open Box H 와 Lower H 는 서로 연동됩니다. 한쪽을 바꾸면 다른쪽이 자동 계산됩니다.</div>
            <div class="hint">Lower H = 상판높이 - 인조대리석 - 걸레받이 - Open Box H</div>
            <div class="hint">Open Box / Lower Cabinet / Drawer Front 색상은 위 Material 카드에서 연동됩니다.</div>
            <div class="hint">하부판은 전면에서 30mm 뒤로 들어갑니다. EP/FILLER 높이는 전체 스택 기준 자동 계산됩니다.</div>
            <div class="btn-wrap">
              <button type="button" class="primary" id="create_btn_mw">전자레인지장 만들기</button>
            </div>
          </div>
        </div>
        <script>
          const MATERIAL_KEYS = [
            'mat_upper_body','mat_upper_open','mat_upper_door','mat_upper_epf',
            'mat_upper_light','mat_top','mat_lower_body','mat_lower_open',
            'mat_lower_door','mat_lower_epf','mat_kick'
          ];
          let currentModule = 'sink_base';
          let shelfManualEdited = false;
          const moduleButtons = document.querySelectorAll('.module-btn');
          const ceilingHeightEl         = document.getElementById('ceiling_height');
          const noMoldingHeightEl       = document.getElementById('no_molding_height');
          const surroundingHeightEl     = document.getElementById('surrounding_height');
          const upperDoorHeightViewEl   = document.getElementById('upper_door_height');
          const upperDoorHeightInputEl  = document.getElementById('upper_door_height_input');
          const midwayHeightEl          = document.getElementById('midway_height');
          const counterHeightEl         = document.getElementById('counter_height');
          const counterHeightInputEl    = document.getElementById('counter_height_input');
          const topThicknessEl          = document.getElementById('top_thickness');
          const lowerHeightEl           = document.getElementById('lower_height');
          const kickHeightEl            = document.getElementById('kick_height');
          const upperBodyHeightEl       = document.getElementById('upper_body_height');
          const upperLightPanelHeightEl = document.getElementById('upper_light_panel_height');
          const upperDoorDropHeightEl   = document.getElementById('upper_door_drop_height');
          const bodyHeightSinkEl    = document.getElementById('body_height_sink');
          const fillerHeightSinkEl  = document.getElementById('filler_height_sink');
          const epHeightSinkEl      = document.getElementById('ep_height_sink');
          const bodyHeightStorageEl   = document.getElementById('body_height_storage');
          const fillerHeightStorageEl = document.getElementById('filler_height_storage');
          const epHeightStorageEl     = document.getElementById('ep_height_storage');
          const bodyHeightMwEl   = document.getElementById('body_height_mw');
          const openHeightMwEl   = document.getElementById('open_height_mw');
          const fillerHeightMwEl = document.getElementById('filler_height_mw');
          const epHeightMwEl     = document.getElementById('ep_height_mw');
          const widthSinkEl    = document.getElementById('width_sink');
          const depthSinkEl    = document.getElementById('depth_sink');
          const widthStorageEl = document.getElementById('width_storage');
          const depthStorageEl = document.getElementById('depth_storage');
          const shelfWidthStorageEl = document.getElementById('shelf_width_storage');
          const shelfDepthStorageEl = document.getElementById('shelf_depth_storage');
          const widthMwEl = document.getElementById('width_mw');
          const depthMwEl = document.getElementById('depth_mw');
          const doorCountSinkEl    = document.getElementById('door_count_sink');
          const doorCountStorageEl = document.getElementById('door_count_storage');
          const createBtnSink    = document.getElementById('create_btn_sink');
          const createBtnStorage = document.getElementById('create_btn_storage');
          const createBtnMw      = document.getElementById('create_btn_mw');
          function numValue(el) {
            const v = parseFloat(el.value);
            return isNaN(v) ? 0 : v;
          }
          function displayValue(value) {
            return value === 0 ? '' : value;
          }
          function calcUpperBodyHeight() {
            return numValue(upperDoorHeightInputEl) - numValue(upperLightPanelHeightEl) - numValue(upperDoorDropHeightEl);
          }
          function calcMidwayHeight() {
            return numValue(ceilingHeightEl) - numValue(noMoldingHeightEl) - numValue(surroundingHeightEl)
                 - numValue(upperDoorHeightInputEl) - numValue(counterHeightInputEl);
          }
          function calcLowerHeight() {
            return numValue(counterHeightInputEl) - numValue(topThicknessEl) - numValue(kickHeightEl);
          }
          function updateAllCalcFields() {
            const upperDoorHeight = numValue(upperDoorHeightInputEl);
            const counterHeight   = numValue(counterHeightInputEl);
            upperDoorHeightViewEl.value = displayValue(upperDoorHeight);
            counterHeightEl.value       = displayValue(counterHeight);
            const midway = calcMidwayHeight();
            midwayHeightEl.value = displayValue(midway < 0 ? 0 : midway);
            const lowerHeight     = calcLowerHeight();
            const safeLowerHeight = lowerHeight < 0 ? 0 : lowerHeight;
            lowerHeightEl.value = displayValue(safeLowerHeight);
            bodyHeightSinkEl.value    = safeLowerHeight;
            bodyHeightStorageEl.value = safeLowerHeight;
            fillerHeightSinkEl.value  = safeLowerHeight;
            fillerHeightStorageEl.value = safeLowerHeight;
            epHeightSinkEl.value    = safeLowerHeight + numValue(kickHeightEl);
            epHeightStorageEl.value = safeLowerHeight + numValue(kickHeightEl);
            const useOpenMwEl    = document.getElementById('use_open_mw');
            const useCabinetMwEl = document.getElementById('use_cabinet_mw');
            const useOpenMw    = useOpenMwEl    ? useOpenMwEl.checked    : true;
            const useCabinetMw = useCabinetMwEl ? useCabinetMwEl.checked : true;
            const openHVal  = parseFloat(openHeightMwEl ? openHeightMwEl.value : 500) || 500;
            const kickVal   = numValue(kickHeightEl);
            const topThkVal = numValue(topThicknessEl);
            const cntHVal   = numValue(counterHeightInputEl);
            const safeMwLowerHeight = Math.max(0, cntHVal - topThkVal - kickVal - openHVal);
            if (bodyHeightMwEl && window._mwLastChanged !== 'lower') {
              bodyHeightMwEl.value = safeMwLowerHeight > 0 ? safeMwLowerHeight : 288;
            }
            let mwStackHeight = 0;
            if (useCabinetMw) mwStackHeight += safeMwLowerHeight;
            if (useOpenMw)    mwStackHeight += openHVal;
            fillerHeightMwEl.value = displayValue(mwStackHeight);
            epHeightMwEl.value     = displayValue(mwStackHeight + kickVal);
            const wMwEl = document.getElementById('width_mw');
            const dMwEl = document.getElementById('depth_mw');
            const wMwLowerEl = document.getElementById('width_mw_lower');
            const dMwLowerEl = document.getElementById('depth_mw_lower');
            if (wMwLowerEl && wMwEl) wMwLowerEl.value = wMwEl.value;
            if (dMwLowerEl && dMwEl) dMwLowerEl.value = dMwEl.value;
            const upperBodyHeight = calcUpperBodyHeight();
            upperBodyHeightEl.value = displayValue(upperBodyHeight < 0 ? 0 : upperBodyHeight);
            const widthValStorage = numValue(widthStorageEl);
            const depthValStorage = numValue(depthStorageEl);
            const carcaseT = parseFloat(document.getElementById('carcase_thickness').value) || 18;
            const calcShelfWidth = Math.max(0, widthValStorage - (carcaseT * 2));
            const calcShelfDepth = Math.max(0, depthValStorage - carcaseT - 5 - 60);
            if (!shelfManualEdited) {
              shelfWidthStorageEl.value = displayValue(calcShelfWidth);
              shelfDepthStorageEl.value = displayValue(calcShelfDepth);
            }
          }
          function normalizePreviewPath(path) {
            if (!path) return '';
            let p = String(path).trim();
            if (!p) return '';
            if (p.startsWith('file:///') || p.startsWith('http://') || p.startsWith('https://')) return p;
            if (/^[A-Za-z]:[\\\\/]/.test(p)) return 'file:///' + p.replace(/\\\\/g, '/');
            return p;
          }
          function setColorPreview(previewEl, colorValue) {
            if (!previewEl) return;
            previewEl.style.background = colorValue;
            previewEl.style.backgroundImage = 'none';
            previewEl.style.backgroundColor = colorValue;
          }
          function setImagePreview(previewEl, path) {
            if (!previewEl) return;
            const previewPath = normalizePreviewPath(path);
            if (!previewPath) {
              previewEl.style.background = 'linear-gradient(135deg, #eeeeee, #cccccc)';
              return;
            }
            previewEl.style.background = "url('" + previewPath + "') center / cover no-repeat";
          }
          function updateSingleMaterialRow(key) {
            const modeEl    = document.getElementById(key + "_mode");
            const colorEl   = document.getElementById(key + "_color");
            const imageWrap = document.getElementById(key + "_image_wrap");
            const textureEl = document.getElementById(key + "_texture");
            const previewEl = document.getElementById(key + "_preview");
            if (!modeEl || !colorEl || !imageWrap) return;
            const isColor = modeEl.value === 'color';
            colorEl.classList.toggle('hidden-row', !isColor);
            imageWrap.classList.toggle('hidden-row', isColor);
            if (previewEl) {
              if (isColor) setColorPreview(previewEl, colorEl.value);
              else setImagePreview(previewEl, textureEl ? textureEl.value : '');
            }
          }
          function updateAllMaterialRows() { MATERIAL_KEYS.forEach(updateSingleMaterialRow); }
          function setupMaterialRows() {
            MATERIAL_KEYS.forEach(key => {
              const modeEl    = document.getElementById(key + "_mode");
              const colorEl   = document.getElementById(key + "_color");
              const textureEl = document.getElementById(key + "_texture");
              if (modeEl)    modeEl.addEventListener('change', () => updateSingleMaterialRow(key));
              if (colorEl)   { colorEl.addEventListener('change', () => updateSingleMaterialRow(key)); colorEl.addEventListener('input', () => updateSingleMaterialRow(key)); }
              if (textureEl) textureEl.addEventListener('input', () => updateSingleMaterialRow(key));
            });
            updateAllMaterialRows();
          }
          function pickTexture(inputId) { sketchup.pick_texture(inputId); }
          function setTexturePathById(inputId, path) {
            const el = document.getElementById(inputId);
            if (!el) return;
            el.value = path || '';
            updateSingleMaterialRow(inputId.replace('_texture', ''));
          }
          function updateDoorRows(prefix, count) {
            for (let i = 1; i <= 4; i++) {
              const row = document.getElementById("door_row_" + prefix + "_" + i);
              if (!row) continue;
              row.classList.toggle('hidden-row', i > count);
            }
          }
          function updateDrawerRowsMw(count) {
            for (let i = 1; i <= 3; i++) {
              const row = document.getElementById("drawer_row_mw_" + i);
              if (!row) continue;
              row.classList.toggle('hidden-row', i > count);
            }
          }
          function collectDoorOptions(prefix, count) {
            const result = [];
            for (let i = 1; i <= count; i++) {
              result.push({
                height: parseFloat(document.getElementById("door_" + prefix + "_" + i + "_height_reduce").value) || 25,
                width:  parseFloat(document.getElementById("door_" + prefix + "_" + i + "_width_reduce").value) || 4,
                hinge:  document.getElementById("door_" + prefix + "_" + i + "_hinge").value,
                open:   document.getElementById("door_" + prefix + "_" + i + "_open").value === 'open'
              });
            }
            return result;
          }
          function collectDrawerFrontOptionsMw(count) {
            const result = [];
            for (let i = 1; i <= count; i++) {
              result.push({
                width:  parseFloat(document.getElementById("drawer_mw_" + i + "_width_reduce").value) || 4,
                height: parseFloat(document.getElementById("drawer_mw_" + i + "_height_reduce").value) || 25,
                state:  document.getElementById("drawer_mw_" + i + "_state").value || 'closed'
              });
            }
            return result;
          }
          function collectMaterialRows() {
            const result = {};
            MATERIAL_KEYS.forEach(key => {
              const modeEl    = document.getElementById(key + "_mode");
              const colorEl   = document.getElementById(key + "_color");
              const textureEl = document.getElementById(key + "_texture");
              result[key] = {
                mode:    modeEl    ? modeEl.value    : 'color',
                color:   colorEl   ? colorEl.value   : '#f5f5f5',
                texture: textureEl ? textureEl.value : ''
              };
            });
            return result;
          }
          function setupUpperCalcInputBehavior() {
            document.querySelectorAll('.calc-wrap .calc-input.yellow').forEach(input => {
              input.addEventListener('focus', () => input.select());
              input.addEventListener('keydown', (e) => {
                if (e.key === 'Enter') {
                  e.preventDefault();
                  if (input.value.trim() === '') input.value = '0';
                  input.blur();
                  updateAllCalcFields();
                }
              });
              input.addEventListener('blur', () => {
                if (input.value.trim() === '') input.value = '0';
                input.style.color = '#d10000';
                updateAllCalcFields();
              });
            });
          }
          function updateSelectedModuleTitle(button) {
            const titleEl = document.getElementById('selected_module_title');
            if (!titleEl || !button) return;
            titleEl.textContent = button.textContent.trim();
          }
          function updateLowerCardsVisibility(moduleName) {
            const sinkWrap    = document.getElementById('lower_cards_wrap_sink');
            const storageWrap = document.getElementById('lower_cards_wrap_storage');
            const mwWrap      = document.getElementById('lower_cards_wrap_mw');
            if (!sinkWrap || !storageWrap || !mwWrap) return;
            sinkWrap.classList.add('hidden-block');
            storageWrap.classList.add('hidden-block');
            mwWrap.classList.add('hidden-block');
            if (moduleName === 'sink_base')      sinkWrap.classList.remove('hidden-block');
            else if (moduleName === 'lower_storage') storageWrap.classList.remove('hidden-block');
            else if (moduleName === 'mw_base')   mwWrap.classList.remove('hidden-block');
          }
          function activateModuleButton(button) {
            document.querySelectorAll('.module-btn').forEach(btn => btn.classList.remove('active'));
            button.classList.add('active');
            currentModule = button.dataset.module || 'sink_base';
            updateSelectedModuleTitle(button);
            updateLowerCardsVisibility(currentModule);
          }
          function enableModuleRowSorting() {
            const rows = document.querySelectorAll('.module-row');
            let draggedBtn = null;
            rows.forEach(row => {
              const buttons = row.querySelectorAll('.module-btn');
              buttons.forEach(btn => {
                btn.setAttribute('draggable', 'true');
                btn.addEventListener('dragstart', (e) => {
                  draggedBtn = btn;
                  btn.classList.add('dragging');
                  if (e.dataTransfer) {
                    e.dataTransfer.effectAllowed = 'move';
                    e.dataTransfer.setData('text/plain', btn.dataset.module || '');
                  }
                });
                btn.addEventListener('dragend', () => {
                  btn.classList.remove('dragging');
                  rows.forEach(r => r.classList.remove('drag-over'));
                  draggedBtn = null;
                });
                btn.addEventListener('dragover', (e) => {
                  e.preventDefault();
                  if (!draggedBtn) return;
                  if (draggedBtn === btn) return;
                  if (draggedBtn.parentElement !== row) return;
                  const rect = btn.getBoundingClientRect();
                  const isAfter = e.clientX > rect.left + rect.width / 2;
                  if (isAfter) {
                    if (btn.nextSibling !== draggedBtn) {
                      row.insertBefore(draggedBtn, btn.nextSibling);
                    }
                  } else {
                    if (btn !== draggedBtn.nextSibling) {
                      row.insertBefore(draggedBtn, btn);
                    }
                  }
                });
              });
              row.addEventListener('dragenter', (e) => {
                e.preventDefault();
                if (!draggedBtn) return;
                if (draggedBtn.parentElement !== row) return;
                row.classList.add('drag-over');
              });
              row.addEventListener('dragover', (e) => {
                e.preventDefault();
              });
              row.addEventListener('dragleave', (e) => {
                if (!row.contains(e.relatedTarget)) {
                  row.classList.remove('drag-over');
                }
              });
              row.addEventListener('drop', (e) => {
                e.preventDefault();
                row.classList.remove('drag-over');
                if (!draggedBtn) return;
                if (draggedBtn.parentElement !== row) return;
                const nonDraggingButtons = Array.from(row.querySelectorAll('.module-btn:not(.dragging)'));
                if (nonDraggingButtons.length === 0) return;
                let inserted = false;
                for (const btn of nonDraggingButtons) {
                  const rect = btn.getBoundingClientRect();
                  const isBefore = e.clientX < rect.left + rect.width / 2;
                  if (isBefore) {
                    row.insertBefore(draggedBtn, btn);
                    inserted = true;
                    break;
                  }
                }
                if (!inserted) {
                  row.appendChild(draggedBtn);
                }
              });
            });
          }
          function buildCommonPayload(prefix) {
            return {
              counter_height: numValue(counterHeightInputEl),
              top_thickness:  numValue(topThicknessEl),
              kick_height:    numValue(kickHeightEl),
              thickness:      parseFloat(document.getElementById('carcase_thickness').value),
              door_thickness: parseFloat(document.getElementById('door_thickness').value),
              body_height:    numValue(document.getElementById("body_height_" + prefix)),
              width:          numValue(document.getElementById("width_" + prefix)),
              depth:          numValue(document.getElementById("depth_" + prefix)),
              door_count:     parseInt(document.getElementById("door_count_" + prefix).value, 10),
              mokchanel_type: document.getElementById('mokchanel_type').value,
              door_options:   collectDoorOptions(prefix, parseInt(document.getElementById("door_count_" + prefix).value, 10)),
              material_rows:  collectMaterialRows(),
              filler_use:     document.getElementById("filler_use_" + prefix).value,
              filler_width:   numValue(document.getElementById("filler_width_" + prefix)),
              filler_depth:   numValue(document.getElementById("filler_depth_" + prefix)),
              filler_height:  numValue(document.getElementById("filler_height_" + prefix)),
              ep_use:         document.getElementById("ep_use_" + prefix).value,
              ep_width:       numValue(document.getElementById("ep_width_" + prefix)),
              ep_height:      numValue(document.getElementById("ep_height_" + prefix))
            };
          }
          moduleButtons.forEach(btn => btn.addEventListener('click', () => activateModuleButton(btn)));
          [
            ceilingHeightEl, noMoldingHeightEl, surroundingHeightEl,
            counterHeightInputEl, topThicknessEl, kickHeightEl,
            upperDoorHeightInputEl, upperLightPanelHeightEl, upperDoorDropHeightEl,
            widthSinkEl, depthSinkEl, widthStorageEl, depthStorageEl,
            widthMwEl, depthMwEl, openHeightMwEl,
            document.getElementById('carcase_thickness'),
            document.getElementById('use_open_mw'),
            document.getElementById('use_cabinet_mw')
          ].forEach(el => {
            if (!el) return;
            el.addEventListener('input', updateAllCalcFields);
            el.addEventListener('change', updateAllCalcFields);
          });
          if (openHeightMwEl) {
            openHeightMwEl.addEventListener('input', () => {
              window._mwLastChanged = 'open';
              updateAllCalcFields();
            });
          }
          if (bodyHeightMwEl) {
            bodyHeightMwEl.addEventListener('input', () => {
              window._mwLastChanged = 'lower';
              const kickVal   = numValue(kickHeightEl);
              const topThkVal = numValue(topThicknessEl);
              const cntHVal   = numValue(counterHeightInputEl);
              const lowerVal  = parseFloat(bodyHeightMwEl.value) || 0;
              const newOpenH  = Math.max(0, cntHVal - topThkVal - kickVal - lowerVal);
              if (openHeightMwEl) openHeightMwEl.value = newOpenH > 0 ? newOpenH : 500;
              updateAllCalcFields();
            });
          }
          shelfWidthStorageEl.addEventListener('input', () => { shelfManualEdited = true; });
          shelfDepthStorageEl.addEventListener('input', () => { shelfManualEdited = true; });
          widthStorageEl.addEventListener('input',  () => { shelfManualEdited = false; });
          depthStorageEl.addEventListener('input',  () => { shelfManualEdited = false; });
          document.getElementById('carcase_thickness').addEventListener('change', () => { shelfManualEdited = false; });
          doorCountSinkEl.addEventListener('change',    () => updateDoorRows('sink',    parseInt(doorCountSinkEl.value, 10)));
          doorCountStorageEl.addEventListener('change', () => updateDoorRows('storage', parseInt(doorCountStorageEl.value, 10)));
          document.getElementById('drawer_count_mw').addEventListener('change', () => {
            updateDrawerRowsMw(parseInt(document.getElementById('drawer_count_mw').value, 10));
          });
          createBtnSink.addEventListener('click', () => {
            sketchup.create_sink_cabinet(JSON.stringify(buildCommonPayload('sink')));
          });
          createBtnStorage.addEventListener('click', () => {
            const data = buildCommonPayload('storage');
            data.shelf_count = parseInt(document.getElementById('shelf_count_storage').value, 10) || 0;
            data.shelf_width = numValue(document.getElementById('shelf_width_storage'));
            data.shelf_depth = numValue(document.getElementById('shelf_depth_storage'));
            sketchup.create_lower_storage_cabinet(JSON.stringify(data));
          });
          createBtnMw.addEventListener('click', () => {
            const drawerCount = parseInt(document.getElementById('drawer_count_mw').value, 10) || 1;
            const depthVal    = numValue(depthMwEl);
            const openHVal    = openHeightMwEl ? (parseFloat(openHeightMwEl.value) || 500) : 500;
            const lowerHVal   = bodyHeightMwEl ? (parseFloat(bodyHeightMwEl.value) || 288) : 288;
            const data = {
              counter_height:  numValue(counterHeightInputEl),
              top_thickness:   numValue(topThicknessEl),
              kick_height:     numValue(kickHeightEl),
              thickness:       parseFloat(document.getElementById('carcase_thickness').value),
              door_thickness:  parseFloat(document.getElementById('door_thickness').value),
              body_height:     lowerHVal,
              width:           numValue(widthMwEl),
              depth:           depthVal,
              mokchanel_type:  document.getElementById('mokchanel_type').value,
              material_rows:   collectMaterialRows(),
              filler_use:      document.getElementById('filler_use_mw').value,
              filler_width:    numValue(document.getElementById('filler_width_mw')),
              filler_depth:    numValue(document.getElementById('filler_depth_mw')),
              filler_height:   numValue(document.getElementById('filler_height_mw')),
              ep_use:          document.getElementById('ep_use_mw').value,
              ep_width:        numValue(document.getElementById('ep_width_mw')),
              ep_height:       numValue(document.getElementById('ep_height_mw')),
              open_enabled:    document.getElementById('use_open_mw').checked,
              cabinet_enabled: document.getElementById('use_cabinet_mw').checked,
              open_height:     openHVal,
              lower_height:    lowerHVal,
              drawer_count:    drawerCount,
              drawer_front_options: collectDrawerFrontOptionsMw(drawerCount)
            };
            sketchup.create_microwave_cabinet(JSON.stringify(data));
          });
          updateAllCalcFields();
          updateDoorRows('sink',    parseInt(doorCountSinkEl.value, 10));
          updateDoorRows('storage', parseInt(doorCountStorageEl.value, 10));
          updateDrawerRowsMw(parseInt(document.getElementById('drawer_count_mw').value, 10));
          setupMaterialRows();
          setupUpperCalcInputBehavior();
          enableModuleRowSorting();
          const activeModuleBtn = document.querySelector('.module-btn.active');
          if (activeModuleBtn) {
            currentModule = activeModuleBtn.dataset.module || 'sink_base';
            updateSelectedModuleTitle(activeModuleBtn);
            updateLowerCardsVisibility(currentModule);
          }
        </script>
      </body>
      </html>
HTML
    @dialog.set_html(html)
    @dialog.add_action_callback("pick_texture") do |dialog, input_id|
      selected = UI.openpanel("이미지 선택", "", "이미지 파일|*.jpg;*.jpeg;*.png;*.bmp;*.gif;*.tif;*.tiff||")
      next unless selected
      dialog.execute_script("setTexturePathById(#{input_id.to_json}, #{selected.to_json})")
    end
    @dialog.add_action_callback("create_sink_cabinet") do |_dialog, json_data|
      data   = JSON.parse(json_data)
      params = parse_common_data(data)
      create_sink_cabinet(params)
    end
    @dialog.add_action_callback("create_lower_storage_cabinet") do |_dialog, json_data|
      data   = JSON.parse(json_data)
      params = parse_common_data(data)
      params[:shelf_count] = data["shelf_count"].to_i
      params[:shelf_width] = data["shelf_width"].to_f.mm
      params[:shelf_depth] = data["shelf_depth"].to_f.mm
      create_lower_storage_cabinet(params)
    end
    @dialog.add_action_callback("create_microwave_cabinet") do |_dialog, json_data|
      data   = JSON.parse(json_data)
      params = parse_common_data(data)
      params[:open_enabled]    = !!data["open_enabled"]
      params[:cabinet_enabled] = !!data["cabinet_enabled"]
      params[:drawer_count]    = data["drawer_count"].to_i
      params[:open_height]     = data["open_height"].to_f.mm
      params[:lower_height]    = data["lower_height"].to_f.mm
      params[:drawer_front_options] = (data["drawer_front_options"] || []).map do |item|
        {
          width:  item["width"].to_f.mm,
          height: item["height"].to_f.mm,
          state:  item["state"].to_s
        }
      end
      # open_height / open_depth 는 create_microwave_cabinet 내부에서 depth - 30mm 로 자동 계산
      create_microwave_cabinet(params)
    end
    @dialog.show
  end
  # -----------------------------
  # 메뉴 / 툴바
  # -----------------------------
  unless file_loaded?(__FILE__)
    menu = UI.menu("Extensions")
    menu.add_item(PLUGIN_NAME)      { show_dialog }
    menu.add_item("전체 도어 열기") { open_all_doors }
    menu.add_item("전체 도어 닫기") { close_all_doors }
    toolbar = UI::Toolbar.new(PLUGIN_NAME)
    cmd_ui = UI::Command.new(PLUGIN_NAME) { show_dialog }
    cmd_ui.tooltip = PLUGIN_NAME
    toolbar.add_item(cmd_ui)
    cmd_open = UI::Command.new("전체 도어 열기") { open_all_doors }
    cmd_open.tooltip = "전체 도어 열기"
    toolbar.add_item(cmd_open)
    cmd_close = UI::Command.new("전체 도어 닫기") { close_all_doors }
    cmd_close.tooltip = "전체 도어 닫기"
    toolbar.add_item(cmd_close)
    toolbar.show
    file_loaded(__FILE__)
  end
end
end
