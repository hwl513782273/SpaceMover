package main

import (
	"context"
	"fmt"
)

// App struct
type App struct {
	ctx             context.Context
	transferStaging string                        // 会话转移预检 staging 目录（执行/放弃后清理）
	transferIndex   *ArchiveIndex                 // 预检出的 manifest
	transferRows    map[string]map[string]RowValue // 预检出的会话行
}

// NewApp creates a new App application struct
func NewApp() *App {
	return &App{}
}

// startup is called when the app starts. The context is saved
// so we can call the runtime methods
func (a *App) startup(ctx context.Context) {
	a.ctx = ctx
	a.startBenefitsScheduler() // 福利调度：每天定点签到/旅行 + 积分定时刷新
}

// Greet returns a greeting for the given name
func (a *App) Greet(name string) string {
	return fmt.Sprintf("Hello %s, It's show time!", name)
}
