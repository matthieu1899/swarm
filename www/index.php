<?php
// Page de test du cluster Swarm : affiche le conteneur PHP qui répond
// et vérifie la connexion à MariaDB (avec un compteur de visites persistant).
$conteneur = gethostname();
$motDePasse = trim(file_get_contents('/run/secrets/db_password'));

try {
    $pdo = new PDO(
        'mysql:host=mariadb;dbname=appdb;charset=utf8mb4',
        'app',
        $motDePasse,
        [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]
    );
    $pdo->exec("CREATE TABLE IF NOT EXISTS visites (
        id INT AUTO_INCREMENT PRIMARY KEY,
        conteneur VARCHAR(64),
        date_visite DATETIME DEFAULT CURRENT_TIMESTAMP
    )");
    $pdo->prepare("INSERT INTO visites (conteneur) VALUES (?)")->execute([$conteneur]);
    $total = $pdo->query("SELECT COUNT(*) FROM visites")->fetchColumn();
    $etatBdd = "OK - $total visites enregistrées";
    $classe = "ok";
} catch (Exception $e) {
    $etatBdd = "ERREUR : " . htmlspecialchars($e->getMessage());
    $classe = "ko";
}
?>
<!DOCTYPE html>
<html lang="fr">
<head>
    <meta charset="utf-8">
    <title>Cluster Swarm - test</title>
    <style>
        body { font-family: sans-serif; max-width: 640px; margin: 60px auto; }
        .ok { color: #1a7f37; }
        .ko { color: #c62828; }
        td { padding: 6px 12px; }
    </style>
</head>
<body>
    <h1>Cluster Docker Swarm</h1>
    <table>
        <tr><td>Conteneur PHP</td><td><strong><?= htmlspecialchars($conteneur) ?></strong></td></tr>
        <tr><td>Base MariaDB</td><td class="<?= $classe ?>"><?= $etatBdd ?></td></tr>
        <tr><td>Date</td><td><?= date('d/m/Y H:i:s') ?></td></tr>
    </table>
    <p>Rechargez la page : le nom du conteneur change selon la réplique PHP qui répond.</p>
</body>
</html>
