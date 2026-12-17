import SwiftUI

// Present from Settings so editing a note never becomes a dictation task.
@MainActor struct MemoryAccessButton:View {
    @ObservedObject var c:Controller
    let containsKey:(String)->Bool
    @ObservedObject private var memory=LongTermMemory.shared
    @State private var presented=false

    private var status:String {
        if memory.loadError != nil {return "读取失败"}
        return memory.sharing ? "共享中":"仅本机"
    }
    var body:some View {
        Button {presented=true} label:{
            Label("长期记忆",systemImage:"brain.head.profile")
        }
        .help("查看、编辑和管理保存到本机的记忆")
        .sheet(isPresented:$presented) {
            MemoryPanel(c:c,memory:memory,containsKey:containsKey)
        }
        Text(status).font(.caption)
            .foregroundStyle(memory.sharing ? SeekDiveStyle.accent : Color.secondary)
            .fixedSize()
    }
}

@MainActor private struct MemoryPanel:View {
    @ObservedObject var c:Controller
    @ObservedObject var memory:LongTermMemory
    let containsKey:(String)->Bool
    @Environment(\.dismiss) private var dismiss
    @State private var editing=false
    @State private var editingID:UUID?
    @State private var draft=""
    @FocusState private var focused:Bool
    @State private var error:String?
    @State private var confirmingRemoval=false
    @State private var removingID:UUID?

    private var trimmed:String {draft.trimmingCharacters(in:.whitespacesAndNewlines)}
    private var overLimit:Bool {trimmed.count>LongTermMemory.maxCharacters}
    private var full:Bool {memory.notes.count>=LongTermMemory.maxNotes}
    private var share:Binding<Bool> {
        Binding(get:{memory.sharing},set:{enabled in
            perform {
                guard !enabled || !memory.notes.contains(where:{containsKey($0.text)}) else {
                    throw Issue("记忆中含有当前密钥。请先删除相关内容。")
                }
                try memory.setSharing(enabled)
            }
        })
    }

    private func perform(_ action:() throws -> Void) {
        error=nil
        do {try action()}
        catch let issue as Issue {error=issue.localizedDescription}
        catch {self.error="无法更新本机记忆。请检查存储空间和文件权限。"}
    }
    private func edit(_ note:LongTermMemory.Note?=nil) {
        error=nil
        draft=note?.text ?? ""
        editingID=note?.id
        editing=true
    }
    private func finishEditing() {
        draft=""
        editingID=nil
        editing=false
        error=nil
    }
    private func save() {
        perform {
            guard !containsKey(trimmed) else {throw Issue("请移除 API Key 后再保存。")}
            try memory.save(trimmed,id:editingID)
            finishEditing()
        }
    }
    private func askRemoval(_ id:UUID?=nil) {
        removingID=id
        confirmingRemoval=true
    }
    private var sharing:some View {
        VStack(alignment:.leading,spacing:6) {
            Toggle("与 DeepSeek 共享长期记忆",isOn:share)
                .toggleStyle(.switch).font(.headline)
                .disabled(memory.loadError != nil && !memory.sharing)
            Text("默认关闭。开启后，每次请 DeepSeek 规划下一步时都会附上通过过滤的记忆。关闭共享或删除记忆无法撤回已发送的内容。已有对话可能复述记忆，关闭主窗口可清空本次会话。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
        }
        .padding(14)
        .background(SeekDiveStyle.accent.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
    }
    private var list:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("已保存 \(memory.notes.count) / \(LongTermMemory.maxNotes) 条")
                    .font(.headline).monospacedDigit()
                Spacer()
                Button {edit()} label:{Label("添加记忆",systemImage:"plus")}
                    .disabled(full || memory.loadError != nil)
                    .help(full ? "已达上限，可编辑或删除已有记忆":"手动添加一条记忆")
            }
            if let reason=memory.loadError {
                ContentUnavailableView("无法读取本机记忆",systemImage:"exclamationmark.triangle",
                                       description:Text(verbatim:reason))
            } else if memory.notes.isEmpty {
                ContentUnavailableView("还没有记忆",systemImage:"note.text",
                                       description:Text("可以添加常用偏好，例如「回答时先给结论，再列出依据」。"))
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(memory.notes) { note in
                            HStack(alignment:.top,spacing:10) {
                                Text(verbatim:note.text)
                                    .textSelection(.enabled).privacySensitive()
                                    .fixedSize(horizontal:false,vertical:true)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                                Button {edit(note)} label:{Image(systemName:"pencil")}
                                    .accessibilityLabel("编辑记忆").help("编辑记忆")
                                Button(role:.destructive) {askRemoval(note.id)} label:{Image(systemName:"trash")}
                                    .accessibilityLabel("删除记忆").help("删除记忆")
                            }
                            .padding(.vertical,10)
                            Divider()
                        }
                    }.padding(.trailing,10)
                }.scrollIndicators(.visible)
            }
        }
    }
    private var editor:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(editingID==nil ? "添加记忆":"编辑记忆").font(.headline)
                Spacer()
                Text("\(trimmed.count) / \(LongTermMemory.maxCharacters) 字")
                    .monospacedDigit().foregroundStyle(overLimit ? Color.red : Color.secondary)
            }
            TextEditor(text:$draft).font(.body).privacySensitive()
                .scrollContentBackground(.hidden).focused($focused)
                .padding(8).background(SeekDiveStyle.surface,in:RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).stroke(focused ? SeekDiveStyle.accent : SeekDiveStyle.stroke))
                .accessibilityLabel("记忆内容")
                .onAppear {focused=true}
            Text(memory.sharing ? "共享已开启。保存后，下次规划时会发送这条记忆。":"本次修改仅在点击「保存」后写入本机。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label("长期记忆",systemImage:"brain.head.profile").font(.title2.bold())
                Spacer()
                if c.continuous {Button("关闭麦克风"){c.toggleListening()}}
                StopTaskButton(c:c)
            }
            Text("只在本机保存你手动添加的记忆。不会自动提取对话、截图或操作记录。请勿填写密码、密钥或其他敏感信息。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal:false,vertical:true)
            sharing
            Group {
                if editing {editor} else {list}
            }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            if let error {
                Label(error,systemImage:"exclamationmark.circle.fill")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            HStack {
                if editing {
                    Spacer()
                    Button("取消"){finishEditing()}.keyboardShortcut(.cancelAction)
                    Button("保存"){save()}.buttonStyle(.borderedProminent)
                        .keyboardShortcut("s",modifiers:.command)
                        .disabled(trimmed.isEmpty || overLimit || memory.loadError != nil)
                } else {
                    Button("清空全部记忆",role:.destructive){askRemoval()}
                        .disabled(memory.notes.isEmpty && memory.loadError==nil)
                    Spacer()
                    Button("完成"){dismiss()}.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(22).frame(width:532,height:504)
        .interactiveDismissDisabled(editing)
        .alert(removingID==nil ? "清空本机全部记忆？":"删除这条记忆？",isPresented:$confirmingRemoval) {
            Button("取消",role:.cancel){}
            Button(removingID==nil ? "清空全部":"删除",role:.destructive) {
                perform {
                    if let id=removingID {try memory.delete(id)}
                    else {try memory.clear()}
                }
            }
        } message:{
            Text("此操作无法撤销，已发送给 DeepSeek 的内容也无法收回。")
        }
    }
}
