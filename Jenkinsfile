// seatlock-gitops CI: every branch's chart, platform charts (monitoring) and ArgoCD manifests are linted, rendered
// and schema-checked, the alert rules unit-tested and the Alertmanager config checked (scripts/validate.sh) before
// ArgoCD can sync them. Job `seatlock-gitops`, defined as code in the app repo
// (seatlock/devtools/jenkins/casc/casc.yaml). Branches named renovate/* are discovered but only built by hand.
// The tools run in images pinned by digest (the same pins as in validate.sh), so a laptop and CI check alike.
pipeline {
    agent any
    options {
        timestamps()
        timeout(time: 15, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '20'))
        disableConcurrentBuilds()
    }
    environment {
        HELM_IMAGE = 'alpine/helm:4.3.2@sha256:a3b9d617c0c30a6c488cebb429c4ba83995a26dc2184599af5fd408a361b2e67'
        KUBECONFORM_IMAGE = 'ghcr.io/yannh/kubeconform:v0.8.0-alpine@sha256:6b90a5f23d846140ce0194fe050b1995e546eba938f3a6bf10c039dd5e24588f'
        PROMETHEUS_IMAGE = 'quay.io/prometheus/prometheus:v3.16.0@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd'
        ALERTMANAGER_IMAGE = 'quay.io/prometheus/alertmanager:v0.35.1@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09'
    }
    stages {
        stage('Lint & render') {
            steps {
                script {
                    // helm needs writable cache/config dirs: the workspace's temp dir, not the container's HOME
                    docker.image(env.HELM_IMAGE).inside('--entrypoint=') {
                        withEnv(["HELM_CACHE_HOME=${pwd(tmp: true)}/helm/cache", "HELM_CONFIG_HOME=${pwd(tmp: true)}/helm/config",
                                 "HELM_DATA_HOME=${pwd(tmp: true)}/helm/data"]) {
                            sh 'scripts/validate.sh render'
                        }
                    }
                }
            }
        }
        stage('Schema check (kubeconform)') {
            steps {
                script {
                    docker.image(env.KUBECONFORM_IMAGE).inside('--entrypoint=') {
                        sh 'PATH="/:$PATH" scripts/validate.sh check'
                    }
                }
            }
        }
        stage('Alert rules (promtool)') {
            steps {
                script {
                    docker.image(env.PROMETHEUS_IMAGE).inside('--entrypoint=') {
                        sh 'scripts/validate.sh rules'
                    }
                }
            }
        }
        stage('Alertmanager config (amtool)') {
            steps {
                script {
                    docker.image(env.ALERTMANAGER_IMAGE).inside('--entrypoint=') {
                        sh 'scripts/validate.sh alertmanager'
                    }
                }
            }
        }
    }
    post {
        always {
            archiveArtifacts artifacts: 'build/validate/**', allowEmptyArchive: true
        }
        cleanup {
            cleanWs()
        }
    }
}
