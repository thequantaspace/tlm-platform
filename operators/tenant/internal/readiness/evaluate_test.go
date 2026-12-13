/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package readiness

import (
	"testing"

	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

const (
	deployed     = "Deployed"
	kindDeploy   = "Deployment"
	widgetPrefix = "Widget alpha: "
	statusTrue   = "True"
	statusFalse  = "False"
	statusKey    = "status"
	typeKey      = "type"
	stsName      = "db"
	objName      = "g"
)

func cond(t, status, reason, message string) map[string]any {
	return map[string]any{typeKey: t, statusKey: status, "reason": reason, "message": message}
}

func child(generation int64, observed *int64, manifest string, conds ...map[string]any) *unstructured.Unstructured {
	u := &unstructured.Unstructured{Object: map[string]any{}}
	u.SetAPIVersion("widget.example.test/v1")
	u.SetKind("Widget")
	u.SetName("alpha")
	u.SetNamespace(releaseNS)
	u.SetGeneration(generation)
	status := map[string]any{}
	if len(conds) > 0 {
		list := make([]any, 0, len(conds))
		for _, c := range conds {
			list = append(list, c)
		}
		status["conditions"] = list
	}
	if observed != nil {
		status["observedGeneration"] = *observed
	}
	if manifest != "" {
		status["deployedRelease"] = map[string]any{"manifest": manifest}
	}
	u.Object[statusKey] = status
	return u
}

func deploy(name string, desired, replicas, ready, updated int32) Workload {
	return Workload{Ref: ObjectRef{APIVersion: appsV1, Kind: kindDeploy, Namespace: releaseNS, Name: name}, Found: true,
		Generation: 1, ObservedGeneration: 1, Desired: desired, Replicas: replicas, Ready: ready, Updated: updated}
}

func sts(current, update string, n int32) Workload {
	w := deploy(stsName, n, n, n, n)
	w.Ref.Kind = kindStatefulSet
	w.CurrentRevision, w.UpdateRevision = current, update
	return w
}

func condObj(found bool, ready *metav1.Condition) ConditionObject {
	return ConditionObject{Ref: ObjectRef{APIVersion: "gadget.example.test/v1", Kind: "Gadget", Namespace: releaseNS, Name: objName},
		Found: found, Ready: ready}
}

func TestEvaluate(t *testing.T) {
	deployedTrue := cond(deployed, statusTrue, "", "")
	ok := child(1, nil, "", deployedTrue)

	tests := []struct {
		name        string
		in          Input
		wantReady   bool
		wantReason  string
		wantMessage []string
	}{
		{"nil child", Input{Child: nil, ReadinessCondition: deployed, Workloads: []Workload{deploy("a", 2, 2, 1, 2)}},
			false, ReasonConditionNotTrue, []string{"child CR does not exist"}},
		{"Irreconcilable wins even with Deployed=True",
			Input{Child: child(1, nil, "", deployedTrue, cond("Irreconcilable", statusTrue, "Err", "bad values")), ReadinessCondition: deployed},
			false, ReasonIrreconcilable, []string{widgetPrefix + "Irreconcilable: bad values"}},
		{"Irreconcilable=False ignored",
			Input{Child: child(1, nil, "", deployedTrue, cond("Irreconcilable", statusFalse, "", "")), ReadinessCondition: deployed},
			true, ReasonServiceReady, nil},
		{"readiness condition missing", Input{Child: child(1, nil, ""), ReadinessCondition: deployed},
			false, ReasonConditionNotTrue, []string{widgetPrefix + "Deployed is missing"}},
		{"readiness condition False with reason",
			Input{Child: child(1, nil, "", cond(deployed, statusFalse, "InstallFailed", "chart broke")), ReadinessCondition: deployed},
			false, ReasonConditionNotTrue, []string{widgetPrefix + "Deployed is False (InstallFailed: chart broke)"}},
		{"readiness condition Unknown without reason",
			Input{Child: child(1, nil, "", cond(deployed, "Unknown", "", "")), ReadinessCondition: deployed},
			false, ReasonConditionNotTrue, []string{widgetPrefix + "Deployed is Unknown"}},
		{"stale status.observedGeneration", Input{Child: child(3, new(int64(2)), "", deployedTrue), ReadinessCondition: deployed},
			false, ReasonConditionNotTrue, []string{widgetPrefix + "Deployed condition is for generation 2, not 3"}},
		{"current status.observedGeneration", Input{Child: child(3, new(int64(3)), "", deployedTrue), ReadinessCondition: deployed},
			true, ReasonServiceReady, nil},
		{"manifest unreadable", Input{Child: child(1, nil, "- not an object\n", deployedTrue), ReadinessCondition: deployed},
			false, ReasonManifestUnreadable, []string{widgetPrefix + "cannot parse status.deployedRelease.manifest: document 1: not a YAML object stream"}},
		{"readable manifest", Input{Child: child(1, nil, "apiVersion: v1\nkind: Service\nmetadata: {name: a}\n", deployedTrue),
			ReadinessCondition: deployed}, true, ReasonServiceReady, nil},
		{"deployment not rolled out", Input{Child: ok, ReadinessCondition: deployed, Workloads: []Workload{deploy("a", 3, 4, 2, 1)}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "deployment/a 2/3 ready, 1/3 updated, 4 replicas"}},
		{"deployment generation not observed", Input{Child: ok, ReadinessCondition: deployed, Workloads: []Workload{func() Workload {
			w := deploy("a", 1, 1, 1, 1)
			w.Generation = 2
			return w
		}()}}, false, ReasonWorkloadsNotReady, []string{"deployment/a 1/1 ready, 1/1 updated, generation 2 not observed"}},
		{"deployment not found", Input{Child: ok, ReadinessCondition: deployed, Workloads: []Workload{{Ref: ObjectRef{Kind: kindDeploy, Name: "a"}}}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "deployment/a not found"}},
		{"statefulset revision mismatch", Input{Child: ok, ReadinessCondition: deployed, Workloads: []Workload{sts("r1", "r2", 2)}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "statefulset/db 2/2 ready, 2/2 updated, revision update in progress"}},
		{"condition object Ready=False", Input{Child: ok, ReadinessCondition: deployed, ConditionObjects: []ConditionObject{
			condObj(true, &metav1.Condition{Type: conditionReady, Status: metav1.ConditionFalse, Reason: "Pending"})}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "gadget.gadget.example.test/g Ready=False (Pending)"}},
		{"condition object missing", Input{Child: ok, ReadinessCondition: deployed, ConditionObjects: []ConditionObject{condObj(false, nil)}},
			false, ReasonWorkloadsNotReady, []string{"gadget.gadget.example.test/g not found"}},
		{"condition object without Ready", Input{Child: ok, ReadinessCondition: deployed, ConditionObjects: []ConditionObject{condObj(true, nil)}},
			false, ReasonWorkloadsNotReady, []string{"gadget.gadget.example.test/g has no Ready condition"}},
		{"core group condition object", Input{Child: ok, ReadinessCondition: deployed, ConditionObjects: []ConditionObject{
			{Ref: ObjectRef{APIVersion: "v1", Kind: "Widget", Name: "w"}, Found: true}}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "widget/w has no Ready condition"}},
		{"several waiting joined", Input{Child: ok, ReadinessCondition: deployed,
			Workloads:        []Workload{{Ref: ObjectRef{Kind: kindDeploy, Name: "a"}}, deploy("b", 1, 1, 1, 1)},
			ConditionObjects: []ConditionObject{condObj(false, nil)}},
			false, ReasonWorkloadsNotReady, []string{widgetPrefix + "deployment/a not found; gadget.gadget.example.test/g not found"}},
		{"ready with replica sums", Input{Child: ok, ReadinessCondition: deployed,
			Workloads:        []Workload{deploy("a", 2, 2, 2, 2), sts("r1", "r1", 3)},
			ConditionObjects: []ConditionObject{condObj(true, &metav1.Condition{Type: conditionReady, Status: metav1.ConditionTrue})}},
			true, ReasonServiceReady, []string{widgetPrefix + "Deployed is True; 3 workloads rolled out (5/5 replicas)"}},
		{"ready without workloads", Input{Child: ok, ReadinessCondition: deployed},
			true, ReasonServiceReady, []string{widgetPrefix + "Deployed is True; 0 workloads rolled out (0/0 replicas)"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got := Evaluate(tt.in)
			g.Expect(got.Ready).To(Equal(tt.wantReady))
			g.Expect(got.Reason).To(Equal(tt.wantReason))
			for _, m := range tt.wantMessage {
				g.Expect(got.Message).To(ContainSubstring(m))
			}
		})
	}
}

func TestEvaluateReplicaSums(t *testing.T) {
	g := NewWithT(t)
	got := Evaluate(Input{Child: nil, Workloads: []Workload{deploy("a", 3, 3, 1, 3), deploy("b", 2, 2, 2, 2)}})
	g.Expect(got.ReadyReplicas).To(Equal(int32(3)))
	g.Expect(got.DesiredReplicas).To(Equal(int32(5)))

	got = Evaluate(Input{Child: child(1, nil, "", cond(deployed, statusTrue, "", "")), ReadinessCondition: deployed,
		Workloads: []Workload{deploy("a", 3, 3, 1, 3)}})
	g.Expect(got.ReadyReplicas).To(Equal(int32(1)))
	g.Expect(got.DesiredReplicas).To(Equal(int32(3)))
}

func TestWorkloadRolledOut(t *testing.T) {
	stale := deploy("a", 1, 1, 1, 1)
	stale.Generation = 2
	notFound := deploy("a", 1, 1, 1, 1)
	notFound.Found = false
	tests := []struct {
		name string
		w    Workload
		want bool
	}{
		{"rolled out", deploy("a", 2, 2, 2, 2), true},
		{"scaled to 0", deploy("a", 0, 0, 0, 0), true},
		{"scaling to 0 with pods left", deploy("a", 0, 1, 0, 0), false},
		{"not found", notFound, false},
		{"stale generation", stale, false},
		{"not all ready", deploy("a", 2, 2, 1, 2), false},
		{"not all updated", deploy("a", 2, 2, 2, 1), false},
		{"surge pod", deploy("a", 2, 3, 2, 2), false},
		{"statefulset same revision", sts("r1", "r1", 1), true},
		{"statefulset revision mismatch", sts("r1", "r2", 1), false},
		{"statefulset without revisions", sts("", "", 1), true},
		{"statefulset with only one revision", sts("r1", "", 1), true},
		{"deployment ignores revisions", func() Workload {
			w := deploy("a", 1, 1, 1, 1)
			w.CurrentRevision, w.UpdateRevision = "x", "y"
			return w
		}(), true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(WorkloadRolledOut(tt.w)).To(Equal(tt.want))
		})
	}
}

func TestParseConditions(t *testing.T) {
	g := NewWithT(t)
	got := ParseConditions([]any{
		"not a map",
		map[string]any{statusKey: statusTrue},
		map[string]any{typeKey: "", statusKey: statusTrue},
		map[string]any{typeKey: conditionReady, statusKey: statusTrue, "reason": "R", "message": "M", "observedGeneration": int64(4)},
		map[string]any{typeKey: "Other", statusKey: 1, "observedGeneration": 4.0},
	})
	g.Expect(got).To(Equal([]metav1.Condition{
		{Type: conditionReady, Status: metav1.ConditionTrue, Reason: "R", Message: "M", ObservedGeneration: 4},
		{Type: "Other"},
	}))
	g.Expect(ParseConditions(nil)).To(BeEmpty())
}

func TestReadyCondition(t *testing.T) {
	g := NewWithT(t)
	g.Expect(ReadyCondition(child(1, nil, ""))).To(BeNil())
	g.Expect(ReadyCondition(&unstructured.Unstructured{Object: map[string]any{}})).To(BeNil())
	g.Expect(ReadyCondition(child(1, nil, "", cond(deployed, statusTrue, "", "")))).To(BeNil())

	u := child(1, nil, "", cond(deployed, statusTrue, "", ""), cond(conditionReady, statusFalse, "Waiting", "soon"))
	c := ReadyCondition(u)
	g.Expect(c).To(Equal(&metav1.Condition{Type: conditionReady, Status: metav1.ConditionFalse, Reason: "Waiting", Message: "soon"}))
	c.Status = metav1.ConditionTrue
	g.Expect(ReadyCondition(u).Status).To(Equal(metav1.ConditionFalse))
}

func TestEvaluateStatefulSetWithoutUpdateRevision(t *testing.T) {
	w := sts("r1", "", 2)
	w.Ready = 1
	got := Evaluate(Input{Child: child(1, nil, "", cond(deployed, statusTrue, "", "")), ReadinessCondition: deployed, Workloads: []Workload{w}})
	NewWithT(t).Expect(got.Message).NotTo(ContainSubstring("revision update in progress"))
}
