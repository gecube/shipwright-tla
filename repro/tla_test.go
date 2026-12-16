// Copyright The Shipwright Contributors
//
// SPDX-License-Identifier: Apache-2.0

// Characterization tests for findings of BuildRunExecutor.tla. They drive the
// real (*ReconcileBuildRun).Reconcile against the controller-runtime fake
// client. PASS means the described behaviour was reproduced; after a fix the
// assertions flip.
package buildrun

import (
	"context"
	"sync/atomic"
	"testing"

	pipelineapi "github.com/tektoncd/pipeline/pkg/apis/pipeline/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/utils/ptr"
	"knative.dev/pkg/apis"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	buildapi "github.com/shipwright-io/build/pkg/apis/build/v1beta1"
	"github.com/shipwright-io/build/pkg/config"
)

const tlaNS = "ns"

var tlaBR = reconcile.Request{NamespacedName: types.NamespacedName{Namespace: tlaNS, Name: "br"}}

func tlaScheme(t *testing.T) *runtime.Scheme {
	s := runtime.NewScheme()
	for _, add := range []func(*runtime.Scheme) error{corev1.AddToScheme, buildapi.AddToScheme, pipelineapi.AddToScheme} {
		if err := add(s); err != nil {
			t.Fatal(err)
		}
	}
	return s
}

func tlaObjects() []client.Object {
	kind := buildapi.NamespacedBuildStrategyKind
	return []client.Object{
		&corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Name: "default", Namespace: tlaNS}},
		&buildapi.BuildStrategy{
			ObjectMeta: metav1.ObjectMeta{Name: "sleep", Namespace: tlaNS},
			Spec: buildapi.BuildStrategySpec{Steps: []buildapi.Step{
				{Name: "build", Image: "busybox", Command: []string{"sleep", "30"}},
			}},
		},
		&buildapi.Build{
			ObjectMeta: metav1.ObjectMeta{Name: "b", Namespace: tlaNS, Generation: 1},
			Spec: buildapi.BuildSpec{
				Source:   &buildapi.Source{Type: buildapi.GitType, Git: &buildapi.Git{URL: "https://github.com/shipwright-io/sample-go"}},
				Strategy: buildapi.Strategy{Name: "sleep", Kind: &kind},
				Output:   buildapi.Image{Image: "registry.invalid/b"},
			},
			Status: buildapi.BuildStatus{Registered: ptr.To(corev1.ConditionTrue), Reason: ptr.To(buildapi.SucceedStatus)},
		},
		&buildapi.BuildRun{
			ObjectMeta: metav1.ObjectMeta{Name: "br", Namespace: tlaNS},
			Spec:       buildapi.BuildRunSpec{Build: buildapi.ReferencedBuild{Name: ptr.To("b")}},
		},
	}
}

func tlaClient(t *testing.T, funcs interceptor.Funcs) client.WithWatch {
	return fake.NewClientBuilder().
		WithScheme(tlaScheme(t)).
		WithObjects(tlaObjects()...).
		WithStatusSubresource(&buildapi.BuildRun{}, &buildapi.Build{}, &pipelineapi.TaskRun{}, &pipelineapi.PipelineRun{}).
		WithInterceptorFuncs(funcs).
		Build()
}

// a new reconciler is what a restarted controller has
func tlaReconciler(t *testing.T, executor string, c client.Client) *ReconcileBuildRun {
	cfg := config.NewDefaultConfig()
	cfg.BuildrunExecutor = executor
	return &ReconcileBuildRun{
		config:                cfg,
		client:                c,
		scheme:                tlaScheme(t),
		setOwnerReferenceFunc: controllerutil.SetControllerReference,
		taskRunnerFactory:     RunnerFactories[executor],
	}
}

func tlaTaskRuns(t *testing.T, c client.Client) []pipelineapi.TaskRun {
	l := &pipelineapi.TaskRunList{}
	if err := c.List(context.Background(), l, client.InNamespace(tlaNS), client.MatchingLabels{buildapi.LabelBuildRun: "br"}); err != nil {
		t.Fatal(err)
	}
	return l.Items
}

func tlaBuildRun(t *testing.T, c client.Client) *buildapi.BuildRun {
	br := &buildapi.BuildRun{}
	if err := c.Get(context.Background(), tlaBR.NamespacedName, br); err != nil {
		t.Fatal(err)
	}
	return br
}

// The Create of the TaskRun reaches the API server, the response does not
// reach the controller (apiserver restart, request timeout). The BuildRun is
// requeued and the create branch runs again: GenerateName gives a second
// TaskRun. The event of the first TaskRun is handled in between and does not
// help while Tekton has not set a condition on it.
func TestTLAAmbiguousCreate(t *testing.T) {
	var failed atomic.Bool
	c := tlaClient(t, interceptor.Funcs{
		Create: func(ctx context.Context, cl client.WithWatch, obj client.Object, opts ...client.CreateOption) error {
			if err := cl.Create(ctx, obj, opts...); err != nil {
				return err
			}
			if _, ok := obj.(*pipelineapi.TaskRun); ok && !failed.Swap(true) {
				return apierrors.NewTimeoutError("request did not complete within requested timeout", 0)
			}
			return nil
		},
	})
	r := tlaReconciler(t, "TaskRun", c)
	if _, err := r.Reconcile(context.Background(), tlaBR); err == nil {
		t.Fatal("first reconcile: want the Create error")
	}
	first := tlaTaskRuns(t, c)
	if len(first) != 1 {
		t.Fatalf("after the first reconcile: %d TaskRuns, want 1", len(first))
	}
	// the create event of the first TaskRun
	if _, err := r.Reconcile(context.Background(), reconcile.Request{NamespacedName: types.NamespacedName{Namespace: tlaNS, Name: first[0].Name}}); err != nil {
		t.Fatalf("TaskRun event: %v", err)
	}
	// the requeued BuildRun
	if _, err := r.Reconcile(context.Background(), tlaBR); err != nil {
		t.Fatalf("second reconcile: %v", err)
	}
	trs := tlaTaskRuns(t, c)
	for _, tr := range trs {
		t.Logf("TaskRun %s", tr.Name)
	}
	t.Logf("BuildRun status.executor: %v", tlaBuildRun(t, c).Status.Executor)
	if len(trs) != 2 {
		t.Fatalf("%d TaskRuns for one BuildRun, reproduction expects 2", len(trs))
	}
}

// The status write that records the TaskRun fails; the error is ignored
// (buildrun.go 492-497). The controller restarts before an event of the
// TaskRun records it: the BuildRun passes the create predicate again and gets
// a second TaskRun.
func TestTLARestartAfterLostStatus(t *testing.T) {
	var failed atomic.Bool
	c := tlaClient(t, interceptor.Funcs{
		SubResourceUpdate: func(ctx context.Context, cl client.Client, sub string, obj client.Object, opts ...client.SubResourceUpdateOption) error {
			if br, ok := obj.(*buildapi.BuildRun); ok && br.Status.Executor != nil && !failed.Swap(true) {
				return apierrors.NewConflict(schema.GroupResource{Group: "shipwright.io", Resource: "buildruns"}, br.Name, nil)
			}
			return cl.SubResource(sub).Update(ctx, obj, opts...)
		},
	})
	if _, err := tlaReconciler(t, "TaskRun", c).Reconcile(context.Background(), tlaBR); err != nil {
		t.Fatalf("first reconcile: %v", err)
	}
	br := tlaBuildRun(t, c)
	if br.Status.Executor != nil || br.Status.CompletionTime != nil {
		t.Fatalf("BuildRun after the lost write: executor %v completion %v", br.Status.Executor, br.Status.CompletionTime)
	}
	// controller.go 58: the restarted controller lists the BuildRun, executor and
	// completionTime are unset, so it is reconciled
	if _, err := tlaReconciler(t, "TaskRun", c).Reconcile(context.Background(), tlaBR); err != nil {
		t.Fatalf("reconcile after restart: %v", err)
	}
	if n := len(tlaTaskRuns(t, c)); n != 2 {
		t.Fatalf("%d TaskRuns for one BuildRun, reproduction expects 2", n)
	}
}

// BUILDRUN_EXECUTOR=PipelineRun: the cancel event of the BuildRun looks the
// executor up by the BuildRun name and by status.taskRunName only. The
// PipelineRun is not found, the create branch marks the BuildRun canceled and
// the PipelineRun is left running.
func TestTLACancelPipelineRun(t *testing.T) {
	c := tlaClient(t, interceptor.Funcs{})
	r := tlaReconciler(t, "PipelineRun", c)
	ctx := context.Background()
	if _, err := r.Reconcile(ctx, tlaBR); err != nil {
		t.Fatalf("first reconcile: %v", err)
	}
	br := tlaBuildRun(t, c)
	if br.Status.Executor == nil || br.Status.Executor.Kind != "PipelineRun" {
		t.Fatalf("executor %v", br.Status.Executor)
	}
	pr := &pipelineapi.PipelineRun{}
	if err := c.Get(ctx, types.NamespacedName{Namespace: tlaNS, Name: br.Status.Executor.Name}, pr); err != nil {
		t.Fatal(err)
	}
	// Tekton runs it
	pr.Status.StartTime = &metav1.Time{Time: metav1.Now().Time}
	pr.Status.SetCondition(&apis.Condition{Type: apis.ConditionSucceeded, Status: corev1.ConditionUnknown, Reason: "Running"})
	if err := c.Status().Update(ctx, pr); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Reconcile(ctx, reconcile.Request{NamespacedName: types.NamespacedName{Namespace: tlaNS, Name: pr.Name}}); err != nil {
		t.Fatalf("PipelineRun event: %v", err)
	}
	// the user cancels
	br = tlaBuildRun(t, c)
	br.Spec.State = buildapi.BuildRunRequestedStatePtr(buildapi.BuildRunStateCancel)
	if err := c.Update(ctx, br); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Reconcile(ctx, tlaBR); err != nil {
		t.Fatalf("cancel reconcile: %v", err)
	}
	br = tlaBuildRun(t, c)
	cond := br.Status.GetCondition(buildapi.Succeeded)
	if err := c.Get(ctx, types.NamespacedName{Namespace: tlaNS, Name: pr.Name}, pr); err != nil {
		t.Fatal(err)
	}
	t.Logf("BuildRun %s/%s completionTime=%v; PipelineRun spec.status=%q", cond.Status, cond.Reason, br.Status.CompletionTime != nil, pr.Spec.Status)
	if cond.Status != corev1.ConditionFalse || cond.Reason != buildapi.BuildRunStateCancel || pr.Spec.Status != "" {
		t.Fatal("reproduction expects a canceled BuildRun and a PipelineRun without a cancel request")
	}
}
